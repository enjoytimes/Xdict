import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Hold ⌥ with the pointer still for `settle`, and the word under it is read: no selection needed.
///
/// Any other key or click while ⌥ is down cancels it until ⌥ is released, so ⌥D (or ⌥ as part of a shortcut)
/// doesn't read the pointer too. A scroll only puts it off until the page is still, then reads the place under the
/// pointer again. Moving more than `stillness` starts the wait again at the new place; a twitch doesn't. Times are
/// the events' own, in seconds.
struct HoverGesture {
    static let settle: TimeInterval = 0.18
    static let stillness: CGFloat = 2
    /// How long after the last scroll the page may still be moving (momentum, smooth scrolling, tiles painted
    /// late): nothing is read before then.
    static let scrollSettle: TimeInterval = 0.6

    private(set) var isHeld = false
    private var spoiled = false
    private var restPoint = CGPoint.zero
    private var restSince: TimeInterval = 0
    private var fired = false
    private var lastScroll = -TimeInterval.infinity
    // Independent of pointer stillness and scroll delays: a hold that never reads is still not a tap.
    private var tap: (key: UInt16, deadline: TimeInterval)?

    /// Returns true on release of a standalone short Option press. `optionKey` identifies a left/right Option event.
    @discardableResult
    mutating func modifiers(optionOnly: Bool, any: Bool, at time: TimeInterval, point: CGPoint,
                            optionKey: UInt16? = nil, mouseButtonDown: Bool = false) -> Bool {
        if !any {
            let tapped = tap.map { $0.key == optionKey && time < $0.deadline } ?? false
            // Forgets the hover, not the page's motion.
            let scroll = lastScroll
            self = HoverGesture()
            lastScroll = scroll
            return tapped
        }
        if optionOnly, !isHeld {
            isHeld = true
            spoiled = false
            fired = false
            restPoint = point
            restSince = time
            if let optionKey, !mouseButtonDown {
                tap = (optionKey, time + Self.settle)
            }
        } else {
            // Another modifier event disqualifies the tap, even if aggregate flags still say Option only.
            tap = nil
            if !optionOnly {
                // ⌥ in a chord, or another modifier alone: not a hover until everything is released.
                isHeld = true
                spoiled = true
            }
        }
        return false
    }

    mutating func moved(to point: CGPoint, at time: TimeInterval) {
        guard isHeld, hypot(point.x - restPoint.x, point.y - restPoint.y) > Self.stillness else { return }
        restPoint = point
        restSince = time
        fired = false
    }

    /// Another key or a click.
    mutating func interrupted() {
        if isHeld { spoiled = true }
        tap = nil
    }

    /// Where to read now, if it is time.
    func due(at time: TimeInterval) -> CGPoint? {
        guard let next = nextCheck, time >= next else { return nil }
        return restPoint
    }

    /// When `due` next could answer, for the timer.
    var nextCheck: TimeInterval? { isHeld && !spoiled && !fired ? max(restSince + Self.settle, lastScroll + Self.scrollSettle) : nil }

    mutating func didFire() { fired = true }

    /// A scroll, ⌥ down or not, puts the read off until the page has settled: momentum still scrolling after ⌥
    /// went down (a flick, then ⌥) must not end the hover, and the place under the pointer is read again once the
    /// page is still, since what it shows has moved.
    mutating func scrolled(at time: TimeInterval, isMomentum: Bool = false) {
        if !isMomentum { tap = nil }
        lastScroll = time
        fired = false
    }
}

/// What a hover read: the word, the sentence around it, and the app it was in.
struct HoverResult: Equatable {
    let word: String
    let context: SentenceContext?
    let bundleID: String?
    /// How this read went (the screen captures it took), for 复制取词诊断信息; empty when Accessibility answered.
    var diagnostics: [String] = []

    /// The same word in the same sentence of the same app is not looked up again while ⌥ stays down. The same
    /// place in it, that is: the second "lead" of "The lead pipe will lead the way" is another word.
    var key: String {
        let place = context.map { "\($0.target.location)" } ?? ""
        return "\(bundleID ?? "")\u{1F}\(word.lowercased())\u{1F}\(context?.sentence ?? "")\u{1F}\(place)"
    }
}

/// A bounded, content-free trace. Reads may finish after cancellation; each attempt owns its own trace.
final class HoverDiagnostics: @unchecked Sendable {
    enum Stage: String {
        case started = "read started"
        case cancelled = "read cancelled"
        case noWindow = "no eligible window (desktop or Dict's own window)"
        case secureInput = "secure input is on: not read"
        case accessibility = "Accessibility started"
        case axSecure = "Accessibility: protected field or Dict's own window"
        case axEmpty = "Accessibility: no word"
        case axWord = "Accessibility: word found"
        case permission = "OCR: Screen Recording not granted"
        case ocr = "OCR started"
        case ocrCPUFallback = "OCR: CPU fallback"
        case ocrEmpty = "OCR: no result"
        case ocrWord = "OCR: word found"
        case busy = "OCR: busy"
        case timeout = "OCR: timed out"
        case captureFailed = "OCR: capture failed"
        case recognitionFailed = "OCR: recognition failed"
        case duplicate = "result already shown"
        case delivered = "result delivered"
    }

    private let lock = NSLock()
    private var stages: [Stage] = []

    func record(_ stage: Stage) {
        lock.lock()
        defer { lock.unlock() }
        if (stage == .cancelled || stage == .ocrCPUFallback) && stages.contains(stage) { return }
        if stages.count < 20 { stages.append(stage) }
    }

    var report: String {
        lock.lock()
        defer { lock.unlock() }
        return stages.map(\.rawValue).joined(separator: "\n")
    }

    /// Never retain an associated capture error's message: it can contain private application data.
    static func screenFailure(_ error: Error) -> Stage {
        switch error {
        case is CancellationError: return .cancelled
        case ScreenText.Failure.permission: return .permission
        case ScreenText.Failure.noWindow: return .noWindow
        case ScreenText.Failure.busy: return .busy
        case ScreenText.Failure.timeout: return .timeout
        case ScreenText.Failure.recognition: return .recognitionFailed
        default: return .captureFailed
        }
    }
}

/// Watches ⌥ and the pointer anywhere on screen and reads the word under the pointer when the gesture says so.
@MainActor
final class HoverWatcher {
    /// Called with what was read; `nil` with `needsScreenRecording` when only the screen could have answered.
    var onRead: (HoverResult) -> Void = { _ in }
    /// Called with a read of the word already shown, when its sentence has moved on screen (scrolled under ⌥).
    var onMoved: (HoverResult) -> Void = { _ in }
    var onNeedsScreenRecording: () -> Void = {}
    var onOptionTap: () -> Void = {}

    /// Only monitor/gesture state and fixed stages, never event characters or pointer coordinates.
    private var monitorStatus = "hover: not started"
    private var eventStatus = "events: none received"
    private var attempt: HoverDiagnostics?
    private var receivedOption = false

    var diagnostics: String {
        ([monitorStatus, eventStatus,
          "Option-only event received: \(receivedOption ? "yes" : "no")",
          "secure input now: \(IsSecureEventInputEnabled() ? "on" : "off")",
          "Accessibility permission now: \(Selection.isTrusted ? "granted" : "not granted")"]
         + [attempt?.report].compactMap { $0 }).joined(separator: "\n")
    }

    private var gesture = HoverGesture()
    private var monitors: [Any] = []
    private var timer: Timer?
    private var reading: Task<Void, Never>?
    private var lastDelivered: String?
    private var lastFrame: CGRect?

    var isEnabled: Bool { !monitors.isEmpty }

    func start() {
        guard monitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .mouseMoved, .keyDown, .leftMouseDown, .rightMouseDown,
                                           .otherMouseDown, .scrollWheel, .leftMouseDragged]
        // Global: events going to other apps. Local: events going to Dict's own panel, which is often key.
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
            return event
        }) { monitors.append(local) }
        monitorStatus = "hover: enabled; monitors installed: \(monitors.count)/2"
        eventStatus = "events: none received since start"
        receivedOption = false
        attempt = nil
    }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        cancel()
        timer?.invalidate()
        timer = nil
        gesture = HoverGesture()
        monitorStatus = "hover: disabled"
    }

    /// ⌥D was pressed: a selection lookup, not a hover.
    func interrupt() {
        gesture.interrupted()
        cancel()
        eventStatus = "events: gesture interrupted"
    }

    private func handle(_ event: NSEvent) {
        let point = Self.pointer()
        var tappedOption = false
        switch event.type {
        case .flagsChanged:
            let flags = event.modifierFlags.intersection([.shift, .control, .option, .command, .function])
            let optionKey: UInt16? = switch Int(event.keyCode) {
            case kVK_Option, kVK_RightOption: event.keyCode
            default: nil
            }
            if flags == .option { receivedOption = true }
            let wasHeld = gesture.isHeld
            tappedOption = gesture.modifiers(optionOnly: flags == .option, any: !flags.isEmpty,
                                             at: event.timestamp, point: point, optionKey: optionKey,
                                             mouseButtonDown: NSEvent.pressedMouseButtons != 0)
            if !gesture.isHeld || gesture.nextCheck == nil {
                cancel()
                if wasHeld && !gesture.isHeld { lastDelivered = nil }
            }
        case .mouseMoved, .leftMouseDragged:
            let before = gesture.nextCheck
            gesture.moved(to: point, at: event.timestamp)
            // Moved off the word being read: that read is for a place the reader left.
            if gesture.nextCheck != before { cancel() }
        case .scrollWheel:
            gesture.scrolled(at: event.timestamp, isMomentum: !event.momentumPhase.isEmpty)
            cancel()
        default:
            interrupt()
        }
        eventStatus = gesture.nextCheck != nil ? "events: received; waiting for stillness" :
            (gesture.isHeld ? "events: received; gesture fired or interrupted" : "events: received; Option not held")
        schedule()
        if tappedOption { onOptionTap() }
    }

    private func schedule() {
        timer?.invalidate()
        timer = nil
        guard let next = gesture.nextCheck else { return }
        let delay = max(0, next - ProcessInfo.processInfo.systemUptime)
        timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
    }

    private func check() {
        guard let point = gesture.due(at: ProcessInfo.processInfo.systemUptime) else { return }
        gesture.didFire()
        reading?.cancel()
        let trace = HoverDiagnostics()
        attempt = trace
        trace.record(.started)
        eventStatus = "events: received; gesture fired"
        reading = Task { [weak self] in
            let outcome = await HoverReader.read(at: point, diagnostics: trace)
            guard let self, !Task.isCancelled else { trace.record(.cancelled); return }
            self.reading = nil
            switch outcome {
            case let .read(result):
                guard result.key != self.lastDelivered else {
                    trace.record(.duplicate)
                    if let frame = result.context?.frame, frame != self.lastFrame {
                        self.lastFrame = frame
                        self.onMoved(result)
                    }
                    return
                }
                self.lastDelivered = result.key
                self.lastFrame = result.context?.frame
                trace.record(.delivered)
                self.onRead(result)
            case .needsScreenRecording:
                self.onNeedsScreenRecording()
            case .nothing:
                break
            }
        }
    }

    private func cancel() {
        if reading != nil { attempt?.record(.cancelled) }
        reading?.cancel()
        reading = nil
    }

    /// The pointer in Accessibility coordinates (origin at the top left of the main display).
    static func pointer() -> CGPoint {
        let mouse = NSEvent.mouseLocation
        return CGPoint(x: mouse.x, y: (NSScreen.screens.first?.frame.height ?? 0) - mouse.y)
    }
}

/// Reads the word under a point: through Accessibility where the app exposes its text, else from the screen.
/// A password field, or any moment macOS has secure input on, is not read at all, from the screen either.
enum HoverReader {
    enum Outcome: Equatable { case read(HoverResult), needsScreenRecording, nothing }

    /// What Accessibility says about the point.
    enum AXRead: Equatable {
        case word(String, SentenceContext?)
        /// Not to be read by any means: a password field, or Dict's own window.
        case secure
        /// No text here that Accessibility exposes.
        case none
    }

    static func read(at point: CGPoint, diagnostics: HoverDiagnostics? = nil) async -> Outcome {
        // The whole read keeps the source it started on (the detached Accessibility read pins it again itself).
        let provider = Reference.current
        return await Reference.pinned(provider) { await read(at: point, provider: provider, diagnostics: diagnostics) }
    }

    private static func read(at point: CGPoint, provider: ReferenceProvider, diagnostics: HoverDiagnostics?) async -> Outcome {
        // Dict's own panel, or the desktop: nothing to read. (Accessibility on Dict's own window would also run its
        // SwiftUI off the main thread.)
        guard let window = ScreenText.window(at: point) else { diagnostics?.record(.noWindow); return .nothing }
        return await read(
            at: point, bundleID: NSRunningApplication(processIdentifier: window.pid)?.bundleIdentifier,
            accessibility: {
                // A cancelled hover stops the detached read too, which checks between its requests.
                let task = Task.detached(priority: .userInitiated) { Reference.pin(provider) { viaAccessibility(at: point) } }
                return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            },
            secureInput: { IsSecureEventInputEnabled() },
            screenPermitted: { ScreenText.isPermitted },
            screen: { point in
                // The log travels with this read's result: a cancelled read's never reaches another's diagnostics.
                do {
                    let grown = try await ScreenText.readGrowing(around: point, onCPUFallback: {
                        diagnostics?.record(.ocrCPUFallback)
                    }, read: { lines, band in
                        ScreenText.word(at: point, in: lines).flatMap { ScreenText.read($0, in: lines, band: band) }
                    })
                    return grown.result.map { ($0.word, $0.context, grown.log) }
                } catch {
                    diagnostics?.record(HoverDiagnostics.screenFailure(error))
                    return nil
                }
            }, diagnostics: diagnostics)
    }

    /// The `--readpoint` diagnostic's read, under a hover's rules: a password field, Dict's own window, or secure
    /// input stops it before the screen is read. Returns the report's lines.
    static func diagnose(at point: CGPoint, accessibility: () async -> AXRead, secureInput: () -> Bool, screenPermitted: () -> Bool,
                         screen: (CGPoint) async -> [String]) async -> [String] {
        guard !secureInput() else { return ["secure input is on: not read"] }
        var report: [String] = []
        let read = await accessibility()
        // Secure input may have come on while Accessibility was asked: the screen is not read then either.
        guard !secureInput() else { return ["secure input is on: not read"] }
        switch read {
        case .secure:
            return ["accessibility: a password field or Dict's own window, not read"]
        case let .word(word, context):
            return ["accessibility: word \(ContextCapture.shown(word)), sentence \(context.map { ContextCapture.shown($0.sentence) } ?? "none")",
                    "accessibility: sentence frame \(context?.frame.map { "\($0)" } ?? "none")"]
        case .none:
            report.append("accessibility: nothing")
        }
        guard screenPermitted() else { return report + ["screen recording: not granted"] }
        return report + (await screen(point))
    }

    /// The read, with its sources passed in (tests pass fakes). Cancellation (the pointer moved, ⌥ was released,
    /// ⌥D was pressed) is checked before the screen is captured and before anything is answered; so is secure input,
    /// which may come on while Accessibility or the screen is being read.
    static func read(at point: CGPoint, bundleID: String?, accessibility: () async -> AXRead, secureInput: () -> Bool,
                     screenPermitted: () -> Bool,
                     screen: (CGPoint) async -> (word: String, context: SentenceContext?, log: [String])?,
                     diagnostics: HoverDiagnostics? = nil) async -> Outcome {
        guard !secureInput() else { diagnostics?.record(.secureInput); return .nothing }
        diagnostics?.record(.accessibility)
        let found = await accessibility()
        guard !Task.isCancelled else { diagnostics?.record(.cancelled); return .nothing }
        guard !secureInput() else { diagnostics?.record(.secureInput); return .nothing }
        switch found {
        case .secure:
            diagnostics?.record(.axSecure)
            return .nothing
        case let .word(word, context):
            diagnostics?.record(.axWord)
            return .read(HoverResult(word: word, context: context, bundleID: bundleID))
        case .none:
            diagnostics?.record(.axEmpty)
        }
        guard screenPermitted() else { diagnostics?.record(.permission); return .needsScreenRecording }
        diagnostics?.record(.ocr)
        let captured = await screen(point)
        guard !Task.isCancelled else { diagnostics?.record(.cancelled); return .nothing }
        guard let read = captured else { diagnostics?.record(.ocrEmpty); return .nothing }
        guard !secureInput() else { diagnostics?.record(.secureInput); return .nothing }
        diagnostics?.record(.ocrWord)
        // The lines read in a code editor are code: the word is looked up without them.
        let context = ContextCapture.isCodeEditor(bundleID) ? nil : read.context
        return .read(HoverResult(word: read.word, context: context, bundleID: bundleID, diagnostics: read.log))
    }

    /// Native text views: the character under the point, checked against its own box (Accessibility answers the
    /// nearest character even over a margin), widened to its word, with the sentence around it.
    /// The words of a page's text run, as UTF-16 ranges: letters, with apostrophes, hyphens and abbreviation dots
    /// inside them ("don't", "well-known", "e.g"); a dash, a digit or anything else ends one.
    static func wordRanges(in text: String) -> [NSRange] {
        pageWord.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).map(\.range)
    }

    private static let pageWord = try! NSRegularExpression(pattern: #"\p{L}[\p{L}\p{M}]*(?:['’.\-]\p{L}[\p{L}\p{M}]*)*"#)

    /// The parts of a hyphenated word the dictionary doesn't have, made of words it has ("debt-service"); nil for one
    /// it has ("well-known"), one with a part it hasn't ("co-op"), or a word without a hyphen.
    static func compoundParts(of word: NSRange, in text: String, isWord: (String) -> Bool = Reference.isWord) -> [NSRange]? {
        let whole = (text as NSString).substring(with: word)
        let parts = whole.components(separatedBy: "-")
        guard parts.count > 1, !isWord(whole), parts.allSatisfy({ !$0.isEmpty && isWord($0) }) else { return nil }
        var start = word.location
        return parts.map { part in
            defer { start += (part as NSString).length + 1 }
            return NSRange(location: start, length: (part as NSString).length)
        }
    }

    /// The word whose box holds `point` (within the tolerance); of several, the one whose middle is nearest, down
    /// then across.
    static func nearestWord(at point: CGPoint, among boxes: [(NSRange, CGRect)]) -> NSRange? {
        var best: (range: NSRange, distance: (CGFloat, CGFloat))?
        for (range, box) in boxes where box.insetBy(dx: -ScreenText.tolerance.width, dy: -ScreenText.tolerance.height).contains(point) {
            let distance = (abs(point.y - box.midY), abs(point.x - box.midX))
            if best == nil || distance < best!.distance { best = (range, distance) }
        }
        return best?.range
    }

    /// A page in Chrome, Safari or an Electron app answers no position-to-character question
    /// (`kAXRangeForPosition`), and Chrome's hit test gives a run's container, or a neighbouring run whose wrapped
    /// frame overlaps the line (measured). But any range of a text run has a box (`kAXBoundsForRange`): the runs
    /// around the hit are cut into words and boxed, and the sentence is read from the page's text markers, as ⌥D
    /// reads a selection's. Nil when no run near the pointer has a word under it.
    static func viaPageText(_ hit: AXUIElement, at point: CGPoint, code: Bool = false) -> AXRead? {
        // One deadline over finding the runs and boxing their words: an app that stops answering costs a quarter
        // second a request, and a hover can't wait for hundreds of them.
        let deadline = Date().addingTimeInterval(pageTextBudget)
        let runs = textRuns(around: hit, at: point, deadline: deadline)
        guard !runs.isEmpty else {
            // Chromium builds a page's tree only for an assistive app that asks: this hover goes to the screen, and
            // the ones after it find the text.
            var pid: pid_t = 0
            var log: [String] = []
            if AXUIElementGetPid(hit, &pid) == .success { ContextCapture.enableChromiumAccessibility(pid: pid, log: &log) }
            return nil
        }
        let texts = runs.map { run -> String in
            AXUIElementSetMessagingTimeout(run, 0.25)
            return ContextCapture.attribute(run, kAXValueAttribute) ?? ""
        }
        guard let (index, word) = pageWord(at: point, in: texts, isWord: Reference.isWord, box: { i, word in
            var range = CFRange(location: word.location, length: word.length)
            guard let rangeValue = AXValueCreate(.cfRange, &range),
                  let boundsValue: AXValue = ContextCapture.parameterized(runs[i], kAXBoundsForRangeParameterizedAttribute, rangeValue) else { return nil }
            var bounds = CGRect.zero
            return AXValueGetValue(boundsValue, .cgRect, &bounds) ? bounds : nil
        }, timeLeft: { Date() < deadline && !Task.isCancelled }) else { return nil }
        let text = texts[index]
        let selected = (text as NSString).substring(with: word)
        // A code editor's page (an Electron one) is its code: the word is looked up without the text around it.
        if code { return SelectedTerm.lookupText(selected).map { .word($0, nil) } }
        var log: [String] = []
        var context = pageContext(of: runs[index], word: word, selected: selected, log: &log)
        if context == nil {
            context = ContextCapture.sentence(in: text, around: word, selected: selected, log: &log)
            if let span = context?.span { context?.frame = ContextCapture.bounds(of: span, in: runs[index]) }
        }
        guard let found = context?.selected ?? SelectedTerm.lookupText(selected) else { return nil }
        return .word(found, context)
    }

    /// How long a hover may spend reading a page's text before it goes to the screen.
    static let pageTextBudget: TimeInterval = 0.6

    /// The word under `point` in a page's text runs, by the boxes `box` gives a range of a run: the first run with a
    /// word under the pointer, the part under it of a compound ("debt-service"). A run too long to box is passed
    /// over; the scan stops, with nothing, when `timeLeft` says so.
    static func pageWord(at point: CGPoint, in runs: [String], isWord: (String) -> Bool, box: (Int, NSRange) -> CGRect?,
                         timeLeft: () -> Bool) -> (run: Int, word: NSRange)? {
        func boxes(_ run: Int, _ ranges: [NSRange], stopPastPoint: Bool = false) -> [(NSRange, CGRect)]? {
            var boxed: [(NSRange, CGRect)] = []
            var sawContaining = false
            for range in ranges {
                guard timeLeft() else { return nil }
                if let bounds = box(run, range), !bounds.isEmpty {
                    // Once a containing word has been seen and subsequent words move to a line strictly below the
                    // pointer, stop boxing the rest of the paragraph while still letting `nearestWord` disambiguate
                    // any overlapping boxes on the pointer's line.
                    if stopPastPoint, sawContaining, bounds.minY > point.y + 4 { break }
                    if bounds.contains(point) { sawContaining = true }
                    boxed.append((range, bounds))
                }
            }
            return boxed
        }
        for (i, text) in runs.enumerated() {
            let words = wordRanges(in: text)
            guard words.count <= maximumScannedWords else { continue }
            guard let boxed = boxes(i, words, stopPastPoint: true) else { return nil }
            guard var word = nearestWord(at: point, among: boxed) else { continue }
            if let parts = compoundParts(of: word, in: text, isWord: isWord), let partBoxes = boxes(i, parts),
               let part = nearestWord(at: point, among: partBoxes) { word = part }
            return (i, word)
        }
        return nil
    }

    /// Whether a child may hold the pointer and is worth going into: its frame does, or tells nothing (Chrome gives
    /// a container over nested frames a frame 1 pt tall, measured; or none).
    static func mayHoldPointer(_ frame: CGRect?, _ point: CGPoint) -> Bool {
        guard let frame else { return true }
        return frame.width < 2 || frame.height < 2 || frame.insetBy(dx: -4, dy: -4).contains(point)
    }

    /// How many words of page text a hover boxes at most.
    static let maximumScannedWords = 400

    /// Text runs whose frame holds the pointer, under the hit element, its parent and its grandparent: Chrome's hit
    /// test can answer a container several levels above the run (seven, measured), or a neighbouring run. Each
    /// level goes only into the children whose frame holds the pointer, down to the runs. Bounded.
    private static func textRuns(around hit: AXUIElement, at point: CGPoint, deadline: Date) -> [AXUIElement] {
        var roots = [hit]
        var element = hit
        for _ in 0..<2 {
            guard let parent: AXUIElement = ContextCapture.attribute(element, kAXParentAttribute),
                  ContextCapture.attribute(parent, kAXRoleAttribute) as String? != "AXWebArea" else { break }
            roots.append(parent)
            element = parent
        }
        func holdsPointer(_ element: AXUIElement) -> Bool {
            frame(of: element).map { $0.insetBy(dx: -4, dy: -4).contains(point) } ?? false
        }
        var runs: [AXUIElement] = []
        var visited: [AXUIElement] = []
        var asked = 0
        for root in roots {
            var level = [root]
            for _ in 0..<12 where !level.isEmpty && asked < 300 && Date() < deadline {
                var next: [AXUIElement] = []
                // Checked before each element's requests, not only between levels: one level can ask about 1,600 frames.
                for current in level where Date() < deadline && !Task.isCancelled {
                    guard !visited.contains(where: { CFEqual($0, current) }) else { continue }
                    visited.append(current)
                    asked += 1
                    AXUIElementSetMessagingTimeout(current, 0.25)
                    if ContextCapture.attribute(current, kAXRoleAttribute) as String? == kAXStaticTextRole as String {
                        if holdsPointer(current), !runs.contains(where: { CFEqual($0, current) }) { runs.append(current) }
                        continue
                    }
                    let children: [AXUIElement] = ContextCapture.attribute(current, kAXChildrenAttribute) ?? []
                    next += children.prefix(80).filter { Date() < deadline && mayHoldPointer(frame(of: $0), point) }
                }
                level = Array(next.prefix(20))
            }
        }
        return runs
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        if let value: AXValue = ContextCapture.attribute(element, "AXFrame") {
            var rect = CGRect.zero
            if AXValueGetValue(value, .cgRect, &rect) { return rect }
        }
        guard let position: AXValue = ContextCapture.attribute(element, kAXPositionAttribute),
              let size: AXValue = ContextCapture.attribute(element, kAXSizeAttribute) else { return nil }
        var origin = CGPoint.zero, extent = CGSize.zero
        guard AXValueGetValue(position, .cgPoint, &origin), AXValueGetValue(size, .cgSize, &extent) else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    /// The sentence around a word of a page's text run, read from the page's text markers.
    private static func pageContext(of run: AXUIElement, word: NSRange, selected: String, log: inout [String]) -> SentenceContext? {
        var element = run
        var host: AXUIElement?
        for _ in 0..<30 {
            guard let parent: AXUIElement = ContextCapture.attribute(element, kAXParentAttribute) else { break }
            if ContextCapture.attribute(parent, kAXRoleAttribute) as String? == "AXWebArea" { host = parent; break }
            element = parent
        }
        guard let host, let runRange: AnyObject = ContextCapture.parameterized(host, "AXTextMarkerRangeForUIElement", run),
              let start = ContextCapture.start(of: runRange, host: host) else { return nil }
        return ContextCapture.webContext(host: host, at: start, plus: word.location, selected: selected,
                                         deadline: Date().addingTimeInterval(0.5), log: &log)
    }

    static func viaAccessibility(at point: CGPoint) -> AXRead {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.25)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success, let hit else { return .none }
        AXUIElementSetMessagingTimeout(hit, 0.25)
        var pid: pid_t = 0
        if AXUIElementGetPid(hit, &pid) == .success, pid == getpid() { return .secure }
        let role: String? = ContextCapture.attribute(hit, kAXRoleAttribute)
        let subrole: String? = ContextCapture.attribute(hit, kAXSubroleAttribute)
        if subrole == (kAXSecureTextFieldSubrole as String) || role == "AXSecureTextField" { return .secure }
        // In a code editor the sentence comes from the comment or string around the word, as ⌥D reads it.
        let code = ContextCapture.isCodeEditor(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier)
        // A text control answers which character is at a point; a page in Chrome or Safari doesn't, or answers
        // with one that isn't under the pointer: its words are boxed instead.
        return viaTextRange(hit, at: point, code: code) ?? viaPageText(hit, at: point, code: code) ?? .none
    }

    /// A text control's word under `point`: the character `kAXRangeForPosition` answers, checked against its box.
    private static func viaTextRange(_ hit: AXUIElement, at point: CGPoint, code: Bool) -> AXRead? {
        var position = point
        guard let positionValue = AXValueCreate(.cgPoint, &position),
              let indexValue: AXValue = ContextCapture.parameterized(hit, kAXRangeForPositionParameterizedAttribute, positionValue),
              let index = ContextCapture.cfRange(indexValue)?.location, let around = neighbours(of: index) else { return nil }
        // The box of the character answered, and of its neighbours: the point must be on one of them.
        let onText = around.contains { i in
            var range = CFRange(location: i, length: 1)
            guard let rangeValue = AXValueCreate(.cfRange, &range),
                  let boundsValue: AXValue = ContextCapture.parameterized(hit, kAXBoundsForRangeParameterizedAttribute, rangeValue) else { return false }
            var bounds = CGRect.zero
            return AXValueGetValue(boundsValue, .cgRect, &bounds) && bounds.insetBy(dx: -ScreenText.tolerance.width, dy: -ScreenText.tolerance.height).contains(point)
        }
        guard onText else { return nil }
        // The text around the index, never past either end of the control's text.
        let value: String? = ContextCapture.attribute(hit, kAXValueAttribute)
        let count: Int? = ContextCapture.attribute(hit, kAXNumberOfCharactersAttribute)
        guard let total = count ?? value.map({ ($0 as NSString).length }), index < total else { return nil }
        let window = textWindow(around: index, total: total, neighborhood: ContextCapture.neighborhood)
        let text: String
        if let value, (value as NSString).length == total {
            text = (value as NSString).substring(with: window.range)
        } else {
            var range = CFRange(location: window.range.location, length: window.range.length)
            guard let rangeValue = AXValueCreate(.cfRange, &range),
                  let read: String = ContextCapture.parameterized(hit, kAXStringForRangeParameterizedAttribute, rangeValue) else { return nil }
            text = read
        }
        let ns = text as NSString
        let local = index - window.range.location
        guard local >= 0, local < ns.length, let word = wordRange(at: local, in: ns) else { return nil }
        var log: [String] = []
        var context = windowContext(text, word: word, clippedStart: window.clippedStart, clippedEnd: window.clippedEnd,
                                    code: code, log: &log)
        if let span = context?.span {
            context?.frame = ContextCapture.bounds(of: NSRange(location: window.range.location + span.location, length: span.length), in: hit)
        }
        guard let found = context?.selected ?? SelectedTerm.lookupText(ns.substring(with: word)) else { return nil }
        return .word(found, context)
    }

    /// The characters either side of `index` and itself; nil for an index no text has (negative, or `Int.max`, which
    /// has nothing after it).
    static func neighbours(of index: Int) -> ClosedRange<Int>? {
        guard index >= 0, index < Int.max else { return nil }
        return max(0, index - 1)...(index + 1)
    }

    /// The sentence around `word` in `text`, the text read around the pointer. In a code editor it comes from the
    /// comment or string the word is in, as ⌥D's does, and has no `span`: it is not a range of `text` to box.
    static func windowContext(_ text: String, word: NSRange, clippedStart: Bool, clippedEnd: Bool, code: Bool,
                              log: inout [String]) -> SentenceContext? {
        let selected = (text as NSString).substring(with: word)
        guard code else {
            return ContextCapture.sentence(in: text, around: word, selected: selected, clippedStart: clippedStart,
                                           clippedEnd: clippedEnd, log: &log)
        }
        guard let prose = CodeProse.narrow(text, selection: word, clippedStart: clippedStart) else { return nil }
        var context = ContextCapture.sentence(in: prose.text, around: prose.selection, selected: selected,
                                              clippedStart: clippedStart && prose.touchesStart,
                                              clippedEnd: clippedEnd && prose.touchesEnd, log: &log)
        context?.span = nil
        return context
    }

    /// The part of a text of `total` units read around `index`: `neighborhood` either way, inside the text, and
    /// whether it was cut at either end (a sentence there may go on).
    static func textWindow(around index: Int, total: Int, neighborhood: Int) -> (range: NSRange, clippedStart: Bool, clippedEnd: Bool) {
        let start = max(0, index - neighborhood)
        let end = min(total, index + neighborhood)
        return (NSRange(location: start, length: max(0, end - start)), start > 0, end < total)
    }

    /// The word (letters, with apostrophes and hyphens inside it) containing `index`.
    static func wordRange(at index: Int, in text: NSString) -> NSRange? {
        func isWordUnit(_ i: Int) -> Bool {
            guard i >= 0, i < text.length, let scalar = Unicode.Scalar(text.character(at: i)) else { return false }
            return CharacterSet.letters.contains(scalar)
                || CharacterSet.decimalDigits.contains(scalar)
                || CharacterSet.nonBaseCharacters.contains(scalar)
        }
        func isJoiner(_ i: Int) -> Bool {
            guard i > 0, i + 1 < text.length else { return false }
            let c = text.character(at: i)
            return (c == 39 || c == 0x2019 || c == 45) && isWordUnit(i - 1) && isWordUnit(i + 1)
        }
        guard isWordUnit(index) else { return nil }
        var start = index, end = index + 1
        while start > 0, isWordUnit(start - 1) || isJoiner(start - 1) { start -= 1 }
        while end < text.length, isWordUnit(end) || isJoiner(end) { end += 1 }
        return NSRange(location: start, length: end - start)
    }
}
