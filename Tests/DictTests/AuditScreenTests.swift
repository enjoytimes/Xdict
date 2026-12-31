import AppKit
import CoreML
import Testing
import Vision
@testable import Dict

/// Reading the screen, cutting sentences and reading them aloud: cases an audit found missing.
struct AuditScreenTests {
    /// A line of monospaced text at (x, y): 7 points a character, 14 high, one word frame per run of non-spaces.
    func line(_ text: String, x: CGFloat, y: CGFloat) -> RecognisedLine {
        let ns = text as NSString
        let words = try! NSRegularExpression(pattern: #"\S+"#).matches(in: text, range: NSRange(location: 0, length: ns.length)).map {
            RecognisedWord(range: $0.range, frame: CGRect(x: x + CGFloat($0.range.location) * 7, y: y, width: CGFloat($0.range.length) * 7, height: 14))
        }
        return RecognisedLine(text: text, frame: CGRect(x: x, y: y, width: CGFloat(ns.length) * 7, height: 14), words: words)
    }

    let band = CGRect(x: 0, y: 100, width: 900, height: 220)

    /// After ⌘C, a word hyphenated across a line break is found as the page search finds it: "inter-\nnational" is
    /// "international", "well-\nknown" is "well-known".
    @Test func aCopiedWordBrokenAcrossLinesIsFound() throws {
        let lines = [line("It was an inter-", x: 100, y: 200), line("national problem.", x: 100, y: 217)]
        let read = try #require(ScreenText.read(copied: "international", near: CGPoint(x: 130, y: 224), in: lines, band: band,
                                                isWord: { _ in false }))
        #expect(read.context?.sentence == "It was an international problem.")
        let known = [line("It was a well-", x: 100, y: 200), line("known fact.", x: 100, y: 217)]
        let compound = try #require(ScreenText.read(copied: "well-known", near: CGPoint(x: 120, y: 224), in: known, band: band,
                                                    isWord: { ["well", "known", "well-known"].contains($0) }))
        #expect(compound.context?.selected == "well-known")
    }

    /// A copy over two lines is as near as its nearest word: the pointer at its end, on the second line, is on it,
    /// however far the first line's part is.
    @Test func aCopyOverTwoLinesIsNearItsEnd() throws {
        let lines = [line("We will take all of these things into", x: 100, y: 200), line("account later on.", x: 100, y: 217)]
        let read = try #require(ScreenText.read(copied: "into account", near: CGPoint(x: 110, y: 224), in: lines, band: band,
                                                isWord: { _ in false }))
        #expect(read.context?.selected == "into account")
    }

    /// A window over two displays: the band is captured on the display the pointer is on, even when most of the
    /// band is on the other.
    @Test func theBandIsCapturedOnThePointersDisplay() throws {
        let displays = [CGRect(x: 0, y: 0, width: 1000, height: 800), CGRect(x: 1000, y: 0, width: 1000, height: 800)]
        let band = CGRect(x: 600, y: 300, width: 700, height: 220)
        let placed = try #require(ScreenText.displayBand(band, displays: displays, pointer: CGPoint(x: 1200, y: 400)))
        #expect(placed.display == 1)
        #expect(placed.band == CGRect(x: 1000, y: 300, width: 300, height: 220))
        #expect(placed.source == CGRect(x: 0, y: 300, width: 300, height: 220))
        // Without a pointer on any of them, the display holding most of it.
        #expect(ScreenText.displayBand(band, displays: displays)?.display == 0)
    }

    /// A closing quote or bracket ends a sentence only after terminal punctuation.
    @Test func aClosingMarkAloneDoesNotEndASentence() {
        #expect(!ContextCapture.isComplete("He called it “unfair”"))
        #expect(!ContextCapture.isComplete("It was the students'"))
        #expect(!ContextCapture.isComplete("The figures (see below)"))
        #expect(ContextCapture.isComplete("“Why?”"))
        #expect(ContextCapture.isComplete("He said “no.”"))
        #expect(ContextCapture.isComplete("(See the note.)"))
    }

    /// A long run of marks after a selection comes off in time to look the word up: each mark used to copy the
    /// whole text (20,000 dots took seconds).
    @Test func aLongRunOfTrailingMarksIsStrippedQuickly() {
        let start = Date()
        #expect(SelectedTerm.stripEdges("word" + String(repeating: ".", count: 20_000))?.core == "word")
        #expect(Date().timeIntervalSince(start) < 1)
        #expect(SelectedTerm.stripEdges("U.S.")?.core == "U.S.")
        #expect(SelectedTerm.stripEdges("word(s)")?.core == "word(s)")
    }

    /// A soft hyphen inside a pasted word leaves it one word to tap.
    @Test func aSoftHyphenKeepsAWordWhole() {
        let text = "An inter\u{00AD}national deal."
        let words = SentenceWords.words(in: text)
        #expect(words.map(\.text) == ["An", "inter\u{00AD}national", "deal"])
        #expect(words.allSatisfy { (text as NSString).substring(with: $0.range) == $0.text })
    }

    /// A string known to be invalid clears the preview; one still arriving (a key half written) keeps it.
    @Test func anInvalidStringClearsThePreview() {
        #expect(StructuredPreview.fields(in: #"{"meaning_zh":"河岸","sentence_zh":"\q"}"#).isEmpty)
        #expect(StructuredPreview.fields(in: #"{"meaning_zh":"河岸","sentence_zh":"\q"#).isEmpty)
        #expect(StructuredPreview.fields(in: #"{"meaning_zh":"河岸","sentence_zh":"\u12"}"#).isEmpty)
        #expect(StructuredPreview.fields(in: #"{"meaning_zh":"河岸","sent"#).meaning == "河岸")
        #expect(StructuredPreview.fields(in: #"{"meaning_zh":"河岸", x"#).isEmpty)
    }

    /// The probe's own profile is checked too: a link left in its place leads it nowhere else.
    @Test func theProbesDefaultProfileIsNoLink() throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        #expect(EdgeSpeech.probeProfile(nil, in: temporary) == temporary.appendingPathComponent("dict-probe-edge"))
        try FileManager.default.createSymbolicLink(at: temporary.appendingPathComponent("dict-probe-edge"),
                                                   withDestinationURL: URL(fileURLWithPath: NSHomeDirectory()))
        #expect(EdgeSpeech.probeProfile(nil, in: temporary) == nil)
    }

    /// When Vision's default compute device (ANE/E5RT) fails, OCR falls back cleanly, reuses the fallback preference,
    /// and never swallows Swift or Vision cancellation.
    @Test func visionFallbackRetriesOnErrorButNotCancellation() throws {
        enum FakeError: Error { case e5rt, cpu }

        var prefer = false
        var primaryCalls = 0
        var fallbackCalls = 0
        var notified = 0
        let ok = try ScreenText.performWithFallback(preferFallback: &prefer, primary: {
            primaryCalls += 1
            return "primary"
        }, fallback: {
            fallbackCalls += 1
            return "cpu"
        }, onFallbackSucceeded: { notified += 1 })
        #expect(ok == "primary")
        #expect(!prefer)
        #expect(primaryCalls == 1)
        #expect(fallbackCalls == 0)
        #expect(notified == 0)

        let recovered: String = try ScreenText.performWithFallback(preferFallback: &prefer, primary: {
            primaryCalls += 1
            throw FakeError.e5rt
        }, fallback: {
            fallbackCalls += 1
            return "cpu"
        }, onFallbackSucceeded: { notified += 1 })
        #expect(recovered == "cpu")
        #expect(prefer)
        #expect(primaryCalls == 2)
        #expect(fallbackCalls == 1)
        #expect(notified == 1)

        // Once latched, subsequent calls skip primary and go straight to fallback.
        let reused: String = try ScreenText.performWithFallback(preferFallback: &prefer, primary: {
            primaryCalls += 1
            return "primary"
        }, fallback: {
            fallbackCalls += 1
            return "cpu-reused"
        }, onFallbackSucceeded: { notified += 1 })
        #expect(reused == "cpu-reused")
        #expect(primaryCalls == 2)
        #expect(fallbackCalls == 2)
        #expect(notified == 1)

        // Swift CancellationError, pre-cancelled task, and Vision VNError.requestCancelled never trigger fallback.
        var fresh = false
        var cancelledFallback = false
        #expect(throws: CancellationError.self) {
            let _: String = try ScreenText.performWithFallback(preferFallback: &fresh, primary: { throw CancellationError() }, fallback: {
                cancelledFallback = true
                return "cpu"
            })
        }
        #expect(!cancelledFallback)
        #expect(!fresh)

        let vnCancelled = NSError(domain: VNErrorDomain, code: VNErrorCode.requestCancelled.rawValue)
        #expect(ScreenText.isVisionCancellation(vnCancelled))
        #expect(throws: CancellationError.self) {
            let _: String = try ScreenText.performWithFallback(preferFallback: &fresh, primary: { throw vnCancelled }, fallback: {
                cancelledFallback = true
                return "cpu"
            })
        }
        #expect(!cancelledFallback)

        #expect(throws: CancellationError.self) {
            let _: String = try ScreenText.performWithFallback(preferFallback: &fresh, isCancelled: { true }, primary: { "primary" }, fallback: {
                cancelledFallback = true
                return "cpu"
            })
        }
        #expect(!cancelledFallback)

        #expect(throws: FakeError.cpu) {
            let _: String = try ScreenText.performWithFallback(preferFallback: &fresh, primary: { throw FakeError.e5rt }, fallback: { throw FakeError.cpu })
        }
        #expect(!fresh)

        let trace = HoverDiagnostics()
        trace.record(.ocrCPUFallback)
        trace.record(.ocrCPUFallback)
        trace.record(HoverDiagnostics.screenFailure(ScreenText.Failure.recognition))
        #expect(trace.report == "OCR: CPU fallback\nOCR: recognition failed")
    }

    /// Strict CPU device selection rejects empty stage maps or stages without a CPU compute device.
    @Test func cpuDeviceSelectionIsStrict() throws {
        #expect(throws: ScreenText.VisionCPUFallbackError.noStages) {
            try ScreenText.cpuDevices(in: [:])
        }
        #expect(throws: ScreenText.VisionCPUFallbackError.cpuUnavailable) {
            try ScreenText.cpuDevices(in: [.main: []])
        }
        let supported = try VNRecognizeTextRequest().supportedComputeStageDevices
        let chosen = try ScreenText.cpuDevices(in: supported)
        #expect(chosen.count == supported.count)
        for device in chosen.values {
            if case .cpu = device { continue }
            Issue.record("Expected CPU compute device, got \(device)")
        }
    }

    /// `readGrowing` rethrows cancellation even after a shorter band succeeded, and logs no secret payload for `.recognition`.
    @Test func readGrowingPropagatesCancellationAndRedactsRecognitionFailure() async throws {
        let window = CGRect(x: 0, y: 0, width: 800, height: 1000)
        let point = CGPoint(x: 200, y: 400)
        var calls = 0
        await #expect(throws: CancellationError.self) {
            _ = try await ScreenText.readGrowing(around: point, window: window, capture: { _ in
                calls += 1
                if calls == 1 { return [line("First band text", x: 100, y: 400)] }
                throw CancellationError()
            }, read: { _, _ in
                ScreenRead(word: "First", context: nil, reachesTop: true, reachesBottom: false)
            })
        }

        calls = 0
        let grown = try await ScreenText.readGrowing(around: point, window: window, capture: { _ in
            calls += 1
            if calls == 1 { return [line("First band text", x: 100, y: 400)] }
            throw ScreenText.Failure.recognition
        }, read: { _, _ in
            ScreenRead(word: "First", context: nil, reachesTop: true, reachesBottom: false)
        })
        #expect(grown.result?.word == "First")
        #expect(grown.log.last?.contains("failed: recognition") == true)
    }

    /// `VisionCancellation` skips work when already cancelled and forwards cancellation to an active `VNRequest`.
    @Test func visionCancellationForwardsToActiveRequest() throws {
        final class SpyRequest: VNRequest, @unchecked Sendable {
            private let lock = NSLock()
            private var didCancel = false
            var cancelled: Bool { lock.withLock { didCancel } }
            override func cancel() {
                lock.withLock { didCancel = true }
                super.cancel()
            }
        }

        let preCancelled = ScreenText.VisionCancellation()
        preCancelled.cancel()
        var ran = false
        #expect(throws: CancellationError.self) {
            try preCancelled.withRequest(SpyRequest()) { ran = true }
        }
        #expect(!ran)

        let active = ScreenText.VisionCancellation()
        let request = SpyRequest()
        try active.withRequest(request) {
            active.cancel()
        }
        #expect(request.cancelled)
        #expect(active.isCancelled)
    }

    /// When ANE OCR stalls past its timeout or is busy (e.g., cold-compiling models), `recogniseBounded` cancels it,
    /// falls back temporarily to CPU without latching `prefersCPUFallback`, and returns to ANE once the gate clears.
    @Test func recogniseBoundedFallsBackTemporarilyToCPUWhenANETimesOutOrIsBusy() async throws {
        final class State: @unchecked Sendable {
            private let lock = NSLock()
            var aneCalls = 0
            var cpuCalls = 0
            var fallbackNotified = 0
            var aneCancelled = false
            let releaseANE = DispatchSemaphore(value: 0)
            func recordANE() { lock.withLock { aneCalls += 1 } }
            func recordCPU() { lock.withLock { cpuCalls += 1 } }
            func recordFallback() { lock.withLock { fallbackNotified += 1 } }
            func markCancelled() { lock.withLock { aneCancelled = true } }
            var snapshot: (ane: Int, cpu: Int, fallback: Int, cancelled: Bool) {
                lock.withLock { (aneCalls, cpuCalls, fallbackNotified, aneCancelled) }
            }
        }

        let aneGate = CaptureGate(lockFile: nil)
        let cpuGate = CaptureGate(lockFile: nil)
        let state = State()
        let beforePreferCPU = ScreenText.prefersCPUFallback

        // 1. ANE stalls past timeout -> cancels ANE token, falls back to temporary CPU, succeeds.
        let first = try await ScreenText.recogniseBounded(
            aneGate: aneGate, cpuGate: cpuGate, aneGateWait: 0.05, cpuGateWait: 0.5, timeout: 0.12, preferCPU: false,
            onCPUFallback: { state.recordFallback() }
        ) { forceCPU, cancellation in
            if forceCPU {
                state.recordCPU()
                return "cpu-1"
            }
            state.recordANE()
            _ = state.releaseANE.wait(timeout: .now() + 2)
            if cancellation.isCancelled { state.markCancelled() }
            return "ane-late"
        }
        #expect(first == "cpu-1")
        #expect(ScreenText.prefersCPUFallback == beforePreferCPU)

        // 2. While the stalled ANE call still holds `aneGate`, a second call immediately falls back to CPU without piling up ANE.
        let second = try await ScreenText.recogniseBounded(
            aneGate: aneGate, cpuGate: cpuGate, aneGateWait: 0.05, cpuGateWait: 0.5, timeout: 0.5, preferCPU: false,
            onCPUFallback: { state.recordFallback() }
        ) { forceCPU, _ in
            if forceCPU {
                state.recordCPU()
                return "cpu-2"
            }
            state.recordANE()
            return "ane-2"
        }
        #expect(second == "cpu-2")
        #expect(state.snapshot.ane == 1)
        #expect(state.snapshot.cpu == 2)
        #expect(state.snapshot.fallback == 2)

        // 3. Release stalled ANE call; once `aneGate` is free again, the next call uses ANE normally.
        state.releaseANE.signal()
        try await Task.sleep(nanoseconds: 80_000_000)
        #expect(state.snapshot.cancelled)

        let third = try await ScreenText.recogniseBounded(
            aneGate: aneGate, cpuGate: cpuGate, aneGateWait: 0.2, cpuGateWait: 0.5, timeout: 0.5, preferCPU: false,
            onCPUFallback: { state.recordFallback() }
        ) { forceCPU, _ in
            if forceCPU {
                state.recordCPU()
                return "cpu-3"
            }
            state.recordANE()
            return "ane-3"
        }
        #expect(third == "ane-3")
        #expect(state.snapshot.ane == 2)
        #expect(state.snapshot.cpu == 2)
    }

    /// Caller cancellation cancels the active Vision token and never triggers CPU fallback.
    @Test func recogniseBoundedPropagatesCancellationWithoutCPUFallback() async throws {
        final class State: @unchecked Sendable {
            private let lock = NSLock()
            var started = false
            var cpuCalled = false
            var cancelled = false
            let release = DispatchSemaphore(value: 0)
            func markStarted() { lock.withLock { started = true } }
            func markCPU() { lock.withLock { cpuCalled = true } }
            func markCancelled() { lock.withLock { cancelled = true } }
            var isStarted: Bool { lock.withLock { started } }
            var snapshot: (cpu: Bool, cancelled: Bool) { lock.withLock { (cpuCalled, cancelled) } }
        }

        let aneGate = CaptureGate(lockFile: nil)
        let cpuGate = CaptureGate(lockFile: nil)
        let state = State()

        let task = Task<String, Error> {
            try await ScreenText.recogniseBounded(
                aneGate: aneGate, cpuGate: cpuGate, aneGateWait: 0.2, cpuGateWait: 0.5, timeout: 5.0, preferCPU: false
            ) { forceCPU, cancellation in
                if forceCPU {
                    state.markCPU()
                    return "cpu"
                }
                state.markStarted()
                _ = state.release.wait(timeout: .now() + 2)
                if cancellation.isCancelled { state.markCancelled() }
                return "ane"
            }
        }
        while !state.isStarted { try await Task.sleep(nanoseconds: 5_000_000) }
        task.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        state.release.signal()
        try await Task.sleep(nanoseconds: 80_000_000)
        #expect(!state.snapshot.cpu)
        #expect(state.snapshot.cancelled)
    }

    /// The background Vision warm-up image renders cleanly off the main thread.
    @Test func warmUpImageRendersText() throws {
        let image = try #require(ScreenText.warmUpImage())
        #expect(image.width == 160)
        #expect(image.height == 40)
    }

    /// Vision reads a line-end em dash as "-" ("demeanor—\neven" → "demeanor-\neven"): when both halves are real
    /// words and neither their hyphenated nor joined form is a word, hovering either half keeps them separate.
    /// True line-break hyphenations ("inter-\nnational") and dictionary compounds ("well-\nknown") still join.
    @Test func lineEndEmDashMisreadAsHyphenDoesNotJoinSeparateWords() throws {
        let words: Set<String> = ["demeanor", "even", "well", "known", "well-known", "international"]
        let isWord: (String) -> Bool = { words.contains($0.lowercased()) }

        let emDashLines = [
            line("physique, and demeanor-", x: 100, y: 200),
            line("even though he was young.", x: 100, y: 217),
        ]
        // Hover over "demeanor-" on line 1 (x = 100 + 16*7 = 212)
        let leftHit = try #require(ScreenText.word(at: CGPoint(x: 220, y: 207), in: emDashLines, isWord: isWord))
        let leftRead = try #require(ScreenText.read(leftHit, in: emDashLines, band: band, isWord: isWord))
        #expect(leftRead.word == "demeanor")

        // Hover over "even" on line 2 (x = 100 + 2*7 = 114)
        let rightHit = try #require(ScreenText.word(at: CGPoint(x: 114, y: 224), in: emDashLines, isWord: isWord))
        let rightRead = try #require(ScreenText.read(rightHit, in: emDashLines, band: band, isWord: isWord))
        #expect(rightRead.word == "even")

        // Dictionary compound across lines still joins from either side.
        let compoundLines = [
            line("It was a well-", x: 100, y: 200),
            line("known fact.", x: 100, y: 217),
        ]
        let wellHit = try #require(ScreenText.word(at: CGPoint(x: 175, y: 207), in: compoundLines, isWord: isWord))
        #expect(ScreenText.read(wellHit, in: compoundLines, band: band, isWord: isWord)?.word == "well-known")
        let knownHit = try #require(ScreenText.word(at: CGPoint(x: 114, y: 224), in: compoundLines, isWord: isWord))
        #expect(ScreenText.read(knownHit, in: compoundLines, band: band, isWord: isWord)?.word == "well-known")

        // Typeset word split across lines still joins from either side.
        let splitLines = [
            line("It was an inter-", x: 100, y: 200),
            line("national problem.", x: 100, y: 217),
        ]
        let interHit = try #require(ScreenText.word(at: CGPoint(x: 185, y: 207), in: splitLines, isWord: isWord))
        #expect(ScreenText.read(interHit, in: splitLines, band: band, isWord: isWord)?.word == "international")
        let nationalHit = try #require(ScreenText.word(at: CGPoint(x: 114, y: 224), in: splitLines, isWord: isWord))
        #expect(ScreenText.read(nationalHit, in: splitLines, band: band, isWord: isWord)?.word == "international")
    }
}

/// Fake voices, silent, as SentenceSpeakerTests uses them.
@MainActor @Suite(.serialized) struct AuditSpeakerTests {
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func hit() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    private func withRemote(deadline: TimeInterval, _ synthesize: @escaping @Sendable (String, Double) async throws -> Data,
                            _ body: (SentenceSpeaker) async throws -> Void) async throws {
        let speaker = SentenceSpeaker()
        speaker.stopsOtherAudio = {}
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("speech-\(UUID().uuidString)")
        let suite = "dict-audit-speaker-\(UUID().uuidString)"
        speaker.defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        speaker.readers = { [.remote(SentenceSpeaker.Remote(name: "Fake", voice: "fake", deadline: deadline, synthesize: synthesize))] }
        speaker.cache = SpeechCache(directory: dir)
        speaker.volume = 0
        defer {
            speaker.stop()
            try? FileManager.default.removeItem(at: dir)
        }
        try await body(speaker)
    }

    private func waitWhileLoading(_ speaker: SentenceSpeaker, at most: TimeInterval = 8) async throws {
        let start = Date()
        while speaker.loading, Date().timeIntervalSince(start) < most { try await Task.sleep(nanoseconds: 20_000_000) }
    }

    /// A voice that ignores being cancelled doesn't hold the sentence past its deadline: the next voice reads.
    @Test func aVoiceIgnoringCancellationIsLeftAtItsDeadline() async throws {
        try await withRemote(deadline: 0.2, { _, _ in
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) { done.resume() }
            }
            return Data()
        }) { speaker in
            let start = Date()
            speaker.speak("Wait for me.")
            try await waitWhileLoading(speaker)
            #expect(!speaker.loading)
            // Well short of the voice's 5 s, with room for a loaded machine.
            #expect(Date().timeIntervalSince(start) < 2.5)
        }
    }

    /// Audio that can't be played is a failure: twice, and the voice rests instead of being asked again.
    @Test func unplayableAudioRestsTheVoice() async throws {
        let calls = Calls()
        try await withRemote(deadline: 1, { _, _ in
            calls.hit()
            return Data("not audio".utf8)
        }) { speaker in
            for sentence in ["One.", "Two.", "Three."] {
                speaker.speak(sentence)
                try await waitWhileLoading(speaker)
            }
            #expect(calls.count == 2)
        }
    }
}
