import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Reads the text currently selected in the frontmost app.
/// First tries the Accessibility API; apps that don't expose it (Chrome, Electron, …)
/// fall back to a simulated ⌘C with the clipboard restored afterwards.
@MainActor
enum Selection {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func promptForAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    /// The selection and, where the app exposes it, the sentence around it. Apps without usable
    /// Accessibility text fall back to a synthetic ⌘C, which yields the text without context.
    static func capture() async -> SelectionCapture? {
        // One capture reads one source, through every stage (Accessibility, the ⌘C fallback, OCR).
        let provider = Reference.current
        return await Reference.pinned(provider) { await captureOnce() }
    }

    private static func captureOnce() async -> SelectionCapture? {
        // ⌘C can't reach a password field, and neither should Accessibility reads.
        if IsSecureEventInputEnabled() { return nil }
        // Read the pointer first, while it still rests where the reader selected: the Accessibility capture below
        // can take seconds, and a ⌘C copy is placed by where the pointer was.
        let mouse = NSEvent.mouseLocation
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let ax = await ContextCapture.capture()
        var log = ax?.log ?? []
        if let ax, !ax.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            log.append(ax.context == nil ? "result: text only" : "result: text + sentence")
            return SelectionCapture(text: ax.text.trimmingCharacters(in: .whitespacesAndNewlines), context: ax.context,
                                    diagnostics: log.joined(separator: "\n"), failure: ax.failure)
        }
        // Without Accessibility permission, macOS silently drops synthetic ⌘C events; fail immediately instead of stalling 1s.
        if !isTrusted || ax?.failure == .permission {
            log.append("result: no Accessibility permission, skipping ⌘C fallback")
            return SelectionCapture(text: "", context: nil, diagnostics: log.joined(separator: "\n"), failure: .permission)
        }
        // Kindle and Apple Books append the book's citation to what they copy.
        let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        guard let copied = await viaCopy().map({ SelectedTerm.withoutCitation($0, from: app) }), !copied.isEmpty else { return nil }
        let word = copied.trimmingCharacters(in: .whitespacesAndNewlines)
        // Safari's PDF view copies fine but never says where the selection is; place it from the text itself.
        let pointer = CGPoint(x: mouse.x, y: primaryHeight - mouse.y)
        let placed = await ContextCapture.contextAtPointer(for: word, pointer: pointer)
        log += placed.log
        var context = placed.context
        var failure = ax?.failure
        // Kindle draws its pages as images: the sentence is read from the screen, at the copy nearest the pointer.
        if context == nil, word.split(whereSeparator: \.isWhitespace).count <= 6 {
            let read = await readFromScreen(word, near: pointer)
            context = read.context
            log += read.log
            if read.needsPermission { failure = .screenRecording }
        }
        log.append(context == nil ? "result: ⌘C copy, no sentence" : "result: ⌘C copy + sentence")
        return SelectionCapture(text: copied, context: context, diagnostics: log.joined(separator: "\n"), failure: failure)
    }

    /// Whether macOS has been asked for Screen Recording in this run: its prompt only ever appears once.
    private static var askedForScreenRecording = false

    /// `word` placed on screen by recognising the text of the window under the pointer.
    private static func readFromScreen(_ word: String, near pointer: CGPoint) async -> (context: SentenceContext?, log: [String], needsPermission: Bool) {
        guard ScreenText.isPermitted else {
            if !askedForScreenRecording {
                askedForScreenRecording = true
                ScreenText.requestPermission()
            }
            return (nil, ["screen: no Screen Recording permission"], true)
        }
        do {
            let grown = try await ScreenText.readGrowing(around: pointer) { lines, band in
                ScreenText.read(copied: word, near: pointer, in: lines, band: band)
            }
            return (grown.result?.context, grown.log + ["screen: \(grown.bundleID ?? "?"), "
                                                        + (grown.result == nil ? "word not found near the pointer" : "placed")], false)
        } catch {
            return (nil, ["screen: \(error)"], false)
        }
    }

    private static func viaCopy() async -> String? {
        let pb = NSPasteboard.general
        let before = pb.changeCount
        let items = pb.pasteboardItems ?? []
        // Inspect every item's metadata first: even an ordinary item must not be materialized if another is private.
        let saved = ClipboardSnapshot.capture(itemTypes: items.map(\.types)) { index, type in
            items[index].data(forType: type)
        }?.map { payloads -> NSPasteboardItem in
            let copy = NSPasteboardItem()
            for (type, data) in payloads { copy.setData(data, forType: type) }
            return copy
        }.filter { !$0.types.isEmpty }
        guard pb.changeCount == before else { return nil }
        let app = NSWorkspace.shared.frontmostApplication?.processIdentifier

        // A private source keeps the still-held ⌥ (from ⌥D) out of the synthetic ⌘C.
        let source = CGEventSource(stateID: .privateState)
        let cKey: CGKeyCode = 8
        let down = CGEvent(keyboardEventSource: source, virtualKey: cKey, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: cKey, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)

        // Wait up to ~1s for the target app to write the clipboard; poll fast at first for native apps (2-8ms).
        var text: String?
        var copied: Int?
        let delays: [UInt64] = [5_000_000, 5_000_000, 10_000_000, 10_000_000]
        for attempt in 0..<52 {
            let ns = attempt < delays.count ? delays[attempt] : 20_000_000
            try? await Task.sleep(nanoseconds: ns)
            // Another app came to the front: ⌘C went to it, or the reader moved on and what is copied now is theirs.
            // Neither is looked up, and their clipboard is left alone.
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app else { return nil }
            if pb.changeCount != before {
                copied = pb.changeCount
                // A newly copied password/ephemeral value is not a lookup either. Never ask its provider for bytes.
                if ClipboardSnapshot.allowsPayloads(itemTypes: (pb.pasteboardItems ?? []).map(\.types)) {
                    text = pb.string(forType: .string)
                }
                break
            }
        }

        // Only undo our own copy; if something else wrote the clipboard since, leave it alone.
        if let copied, pb.changeCount == copied {
            pb.clearContents()
            if let saved, !saved.isEmpty { pb.writeObjects(saved) }
        }

        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty ?? true) ? nil : trimmed
    }
}

/// Metadata is checked across the whole clipboard before the first (possibly lazy) payload is requested.
enum ClipboardSnapshot {
    private static let privateTypes: Set<String> = [
        "org.nspasteboard.ConcealedType",
        "org.nspasteboard.TransientType",
        "org.nspasteboard.AutoGeneratedType",
        "de.petermaurer.TransientPasteboardType",
    ]

    static func allowsPayloads(itemTypes: [[NSPasteboard.PasteboardType]]) -> Bool {
        !itemTypes.joined().contains { privateTypes.contains($0.rawValue) }
    }

    /// Nil means discard the entire snapshot, not just the marked item; it must never be restored later.
    static func capture(itemTypes: [[NSPasteboard.PasteboardType]],
                        load: (Int, NSPasteboard.PasteboardType) -> Data?) -> [[NSPasteboard.PasteboardType: Data]]? {
        guard allowsPayloads(itemTypes: itemTypes) else { return nil }
        return itemTypes.enumerated().map { index, types in
            var payloads: [NSPasteboard.PasteboardType: Data] = [:]
            // File promises must not be materialized just to save the clipboard.
            for type in types where !type.rawValue.localizedCaseInsensitiveContains("promise") {
                payloads[type] = load(index, type)
            }
            return payloads
        }
    }
}
