import AppKit
import Foundation
import Testing
@testable import Dict

/// Text read out of a code editor is sent to the model as a sentence only when it is a comment's or a string's
/// prose: never the code, or a key, around the word.
struct AuditCodeProseTests {
    func range(of word: String, in text: String) -> NSRange { (text as NSString).range(of: word) }

    /// The 800 characters read around a selection can start inside a long docstring: its closing `"""` then reads as
    /// an opener, and the code after it as the docstring's prose.
    @Test func aClippedWindowDoesNotTakeCodeForADocstring() {
        let window = """
         the rest of a long docstring that started before the window.
            \"\"\"
            result = transform(items)
            return compute(result)

        def g():
            \"\"\"Explain the result.\"\"\"
        """
        #expect(CodeProse.narrow(window, selection: range(of: "compute", in: window), clippedStart: true) == nil)
    }

    /// A docstring in a clipped window that reads as prose is still prose, calls named in it and all.
    @Test func aClippedWindowKeepsAProseDocstring() {
        let window = """
        x = 1
        def g():
            \"\"\"Compute f(x) for every item in the list.\"\"\"
        """
        let prose = CodeProse.narrow(window, selection: range(of: "every", in: window), clippedStart: true)
        #expect(prose?.text == "Compute f(x) for every item in the list.")
    }

    /// A key in the prose never leaves with its sentence: it is masked where it stands, and a selection inside it gives
    /// no sentence at all.
    @Test func aCredentialIsMaskedOrRefused() {
        let header = "headers = {\"Authorization\": \"Bearer sk-live-secret\"}"
        #expect(CodeProse.narrow(header, selection: range(of: "Bearer", in: header)) == nil)
        let comment = "# key for staging: " + "sk_" + "live_4eC39HqLyjWDarjtT1zdp7dc"
        let masked = CodeProse.narrow(comment, selection: range(of: "staging", in: comment))?.text
        #expect(masked == "key for staging: " + String(repeating: "•", count: 32))
        let message = "msg = \"use token " + "ghp_" + "16C7e42F292c6912E7710c838347Ae178B4a here\""
        #expect(CodeProse.narrow(message, selection: range(of: "token", in: message))?.text.contains("ghp_") == false)
    }

    /// A commit hash cited in a comment hides the hash, not the sentence.
    @Test func aHashInACommentKeepsTheSentence() {
        let comment = "# Fixed in e3b0c44298fc1c149afbf4c8996fb92427ae41e4 after the review."
        let prose = CodeProse.narrow(comment, selection: range(of: "review", in: comment))?.text
        #expect(prose?.hasPrefix("Fixed in ••••") == true && prose?.hasSuffix(" after the review.") == true)
    }

    /// A docstring in a clipped window with an example line among its prose, or JSDoc tags, is still prose.
    @Test func aClippedDocstringWithAnExampleIsProse() {
        let python = """
        def g(items):
            \"\"\"Transform every item before it is counted.

            result = transform(items)
            The result keeps the order of the list.
            \"\"\"
        """
        #expect(CodeProse.narrow(python, selection: range(of: "order", in: python), clippedStart: true)?.text
                    .contains("The result keeps the order of the list.") == true)
        let javadoc = """
        /**
         * Counts the items in the list.
         * @param items the list to count
         */
        """
        #expect(CodeProse.narrow(javadoc, selection: range(of: "Counts", in: javadoc), clippedStart: true) != nil)
        // The example line itself is code.
        #expect(CodeProse.narrow(python, selection: range(of: "transform(", in: python), clippedStart: true) == nil)
    }

    /// Words that merely sit near such a shape stay prose.
    @Test func ordinaryProseIsKept() {
        let code = "msg = \"The bearer of bad news lost version 2 of the build.\""
        #expect(CodeProse.narrow(code, selection: range(of: "bearer", in: code))?.text == "The bearer of bad news lost version 2 of the build.")
    }
}

/// A hover in a code editor reads the sentence as ⌥D does: from the comment or string, never the code.
struct AuditHoverCodeTests {
    func context(_ text: String, _ word: String, code: Bool) -> SentenceContext? {
        var log: [String] = []
        return HoverReader.windowContext(text, word: (text as NSString).range(of: word), clippedStart: false, clippedEnd: false,
                                         code: code, log: &log)
    }

    @Test func aHoverInCodeHasNoSentence() {
        let text = "token = \"Bearer abcdefgh12345678\"\nclient.lead(token)\n"
        #expect(context(text, "lead", code: true) == nil)
        // Outside a code editor the same text is read as it is.
        #expect(context(text, "lead", code: false) != nil)
    }

    @Test func aHoverInACommentReadsTheComment() {
        let text = "# The lead pipe will lead the way.\nx = lead(1)\n"
        let found = context(text, "lead", code: true)
        #expect(found?.sentence == "The lead pipe will lead the way.")
        // Its span is in the comment's prose, not the editor's text: no box is looked up with it.
        #expect(found?.span == nil)
    }

    /// What the screen read in a code editor is code around the word: the word is looked up, without it.
    @Test func theScreenInACodeEditorGivesNoSentence() async {
        let sentence = SentenceContext.locating("lead", in: "let key = lead(token)")
        let read = await HoverReader.read(at: .zero, bundleID: "com.microsoft.VSCode", accessibility: { .none }, secureInput: { false },
                                          screenPermitted: { true }, screen: { _ in ("lead", sentence, []) })
        #expect(read == .read(HoverResult(word: "lead", context: nil, bundleID: "com.microsoft.VSCode")))
        let elsewhere = await HoverReader.read(at: .zero, bundleID: "com.apple.Preview", accessibility: { .none }, secureInput: { false },
                                               screenPermitted: { true }, screen: { _ in ("lead", sentence, []) })
        #expect(elsewhere == .read(HoverResult(word: "lead", context: sentence, bundleID: "com.apple.Preview")))
    }
}

/// Secure input turned on while Accessibility was asked stops the read there.
@MainActor
struct AuditHoverSecureTests {
    final class Flip: @unchecked Sendable {
        var calls = 0
        /// Off for the first ask, on after.
        func secure() -> Bool { calls += 1; return calls > 1 }
    }

    @Test func secureInputDuringAccessibilityStopsTheScreen() async {
        let flip = Flip(), screen = Recorder()
        let outcome = await HoverReader.read(at: .zero, bundleID: "x", accessibility: { .none }, secureInput: flip.secure,
                                             screenPermitted: { true }, screen: { _ in screen.add("ocr"); return ("river", nil, []) })
        #expect(outcome == .nothing && screen.all.isEmpty)
    }

    @Test func secureInputDuringAccessibilityDropsItsWord() async {
        let flip = Flip()
        let outcome = await HoverReader.read(at: .zero, bundleID: "x", accessibility: { .word("bank", nil) }, secureInput: flip.secure,
                                             screenPermitted: { true }, screen: { _ in nil })
        #expect(outcome == .nothing)
    }

    @Test func secureInputDuringTheScreenDropsItsWord() async {
        let flip = Flip()
        // Off before and after Accessibility, on once the screen was read.
        let outcome = await HoverReader.read(at: .zero, bundleID: "x", accessibility: { .none },
                                             secureInput: { flip.calls += 1; return flip.calls > 2 },
                                             screenPermitted: { true }, screen: { _ in ("river", nil, []) })
        #expect(outcome == .nothing)
    }

    @Test func theDiagnosticStopsToo() async {
        let flip = Flip(), screen = Recorder()
        let lines = await HoverReader.diagnose(at: .zero, accessibility: { .none }, secureInput: flip.secure,
                                               screenPermitted: { true }, screen: { _ in screen.add("ocr"); return ["ocr"] })
        #expect(screen.all.isEmpty && lines.last == "secure input is on: not read")
    }
}

struct AuditHoverDiagnosticsTests {
    @Test func failedAXRecordsPermissionWithoutCapturingContent() async {
        let trace = HoverDiagnostics()
        let outcome = await HoverReader.read(at: .zero, bundleID: "private-app", accessibility: { .none },
                                             secureInput: { false }, screenPermitted: { false },
                                             screen: { _ in Issue.record("must not capture"); return nil }, diagnostics: trace)
        #expect(outcome == .needsScreenRecording)
        #expect(trace.report == "Accessibility started\nAccessibility: no word\nOCR: Screen Recording not granted")
    }

    @Test func successTraceNeverRetainsWordsSentencesOrScreenLogs() async {
        let trace = HoverDiagnostics()
        let secret = "confidential-content"
        _ = await HoverReader.read(at: .zero, bundleID: secret, accessibility: { .none }, secureInput: { false },
                                   screenPermitted: { true },
                                   screen: { _ in (secret, SentenceContext.locating(secret, in: secret), [secret]) }, diagnostics: trace)
        #expect(trace.report == "Accessibility started\nAccessibility: no word\nOCR started\nOCR: word found")
        #expect(!trace.report.contains(secret))
    }

    @Test func secureInputRecordsWhyNeitherSourceRan() async {
        let trace = HoverDiagnostics()
        let outcome = await HoverReader.read(at: .zero, bundleID: nil,
                                             accessibility: { Issue.record("must not ask AX"); return .none },
                                             secureInput: { true }, screenPermitted: { true },
                                             screen: { _ in Issue.record("must not capture"); return nil }, diagnostics: trace)
        #expect(outcome == .nothing)
        #expect(trace.report == "secure input is on: not read")
    }

    @Test func cancelledAccessibilityCannotStartOCR() async {
        let trace = HoverDiagnostics()
        let task = Task {
            await HoverReader.read(at: .zero, bundleID: nil, accessibility: {
                withUnsafeCurrentTask { $0?.cancel() }
                return .none
            }, secureInput: { false }, screenPermitted: { true },
            screen: { _ in Issue.record("cancelled read must not capture"); return nil }, diagnostics: trace)
        }
        #expect(await task.value == .nothing)
        #expect(trace.report == "Accessibility started\nread cancelled")
    }

    @Test func cancelledOCRDoesNotReportAnEmptyResult() async {
        let trace = HoverDiagnostics()
        let task = Task {
            await HoverReader.read(at: .zero, bundleID: nil, accessibility: { .none },
                                   secureInput: { false }, screenPermitted: { true }, screen: { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return nil
            }, diagnostics: trace)
        }
        #expect(await task.value == .nothing)
        #expect(trace.report == "Accessibility started\nAccessibility: no word\nOCR started\nread cancelled")
    }

    @Test func screenErrorsAreClassifiedWithoutTheirMessages() {
        #expect(HoverDiagnostics.screenFailure(ScreenText.Failure.busy) == .busy)
        #expect(HoverDiagnostics.screenFailure(ScreenText.Failure.timeout) == .timeout)
        #expect(HoverDiagnostics.screenFailure(ScreenText.Failure.noWindow) == .noWindow)
        #expect(HoverDiagnostics.screenFailure(ScreenText.Failure.capture("private title")) == .captureFailed)
        #expect(HoverDiagnostics.screenFailure(CancellationError()) == .cancelled)
    }

    @Test func attemptsAreIndependentAndBounded() {
        let old = HoverDiagnostics(), current = HoverDiagnostics()
        current.record(.started)
        for _ in 0..<100 { old.record(.cancelled) }
        #expect(old.report == "read cancelled")
        for _ in 0..<100 { old.record(.ocr) }
        #expect(old.report.split(separator: "\n").count == 20)
        #expect(current.report == "read started")
    }
}

struct AuditHoverMiscTests {
    /// "The lead pipe will lead the way": the second "lead" is another word to look up, though the sentence is the same.
    @Test func anotherOccurrenceIsAnotherRead() {
        let sentence = "The lead pipe will lead the way."
        let first = SentenceContext(sentence: sentence, target: NSRange(location: 4, length: 4))
        let second = SentenceContext(sentence: sentence, target: NSRange(location: 19, length: 4))
        #expect(HoverResult(word: "lead", context: first, bundleID: "x").key != HoverResult(word: "lead", context: second, bundleID: "x").key)
        #expect(HoverResult(word: "lead", context: first, bundleID: "x").key == HoverResult(word: "Lead", context: first, bundleID: "x").key)
    }

    /// An index an app answered at the very top of `Int` has no neighbour after it: no read, rather than a trap.
    @Test func theCharactersAroundAnIndex() {
        #expect(HoverReader.neighbours(of: 0) == 0...1)
        #expect(HoverReader.neighbours(of: 5) == 4...6)
        #expect(HoverReader.neighbours(of: -1) == nil)
        #expect(HoverReader.neighbours(of: Int.max) == nil)
    }

    /// Scrolling with ⌥ down puts the read off, then reads the place under the pointer again: it doesn't cancel.
    @Test func aScrollRearmsTheHover() {
        let p = CGPoint(x: 10, y: 10)
        var g = HoverGesture()
        g.modifiers(optionOnly: true, any: true, at: 0, point: p)
        #expect(g.due(at: 0.2) == p)
        g.didFire()
        g.scrolled(at: 1)
        #expect(g.due(at: 1.2) == nil)
        #expect(g.due(at: 1 + HoverGesture.scrollSettle) == p)
    }
}

/// `--clickprobe word#n`: the nth on-screen occurrence, counted from one.
struct AuditClickProbeTests {
    @Test(arguments: [
        ("lead", "lead", 1), ("lead#2", "lead", 2), ("lead#x", "lead", 1),
    ])
    func aTarget(argument: String, word: String, nth: Int) {
        let target = ContextCapture.probeTarget(argument)
        #expect(target?.word == word && target?.nth == nth)
    }

    @Test(arguments: ["", "#2", "lead#0", "lead#-1"])
    func noTarget(argument: String) {
        #expect(ContextCapture.probeTarget(argument) == nil)
    }
}
