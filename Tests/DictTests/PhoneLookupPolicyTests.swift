import Foundation
import Testing
@testable import Dict

struct PhoneLookupPolicyTests {
    @Test(arguments: ["account", "well-known", "COVID-19", "3D", "B2B", "café", "take care", "The birds are singing."])
    func ordinaryQueriesAreAllowed(_ text: String) {
        #expect(PhoneLookupPolicy.assess(text, source: .clipboard) == .allowed(text))
    }

    @Test func kindleCitationIsRemovedBeforeAssessment() {
        #expect(PhoneLookupPolicy.assess("account\n\n\nAuthor. Title. Kindle Edition.", source: .clipboard) == .allowed("account"))
    }

    @Test(arguments: ["123456", "123 456", "12-34-56", "１２３４５６"])
    func numericOTPRequiresConfirmation(_ text: String) {
        #expect(PhoneLookupPolicy.assess(text, source: .clipboard) == .confirmationRequired(text, .numeric))
    }

    @Test(arguments: ["example@example.invalid", "https://example.invalid/path", "Bearer synthetic-token", "api_key=synthetic",
                      "abcdef0123456789abcdef0123456789", "01234567-89ab-cdef-0123-456789abcdef", "AbCdEf0123456789AbCdEf+/=="])
    func credentialLikeContentRequiresConfirmation(_ text: String) {
        #expect(PhoneLookupPolicy.assess(text, source: .clipboard) == .confirmationRequired(text, .credentialLike))
    }

    @Test func automaticCharacterAndWordBoundaries() {
        for count in [119, 120, 121] {
            let text = String(repeating: "g", count: count)
            #expect(PhoneLookupPolicy.assess(text, source: .clipboard) ==
                    (count <= 120 ? .allowed(text) : .confirmationRequired(text, .longText)))
        }
        for count in [20, 21] {
            let text = Array(repeating: "a", count: count).joined(separator: " ")
            #expect(PhoneLookupPolicy.assess(text, source: .clipboard) ==
                    (count == 20 ? .allowed(text) : .confirmationRequired(text, .longText)))
        }
        #expect(PhoneLookupPolicy.assess("two\nlines", source: .clipboard) == .confirmationRequired("two\nlines", .longText))
    }

    @Test func hardLimitsNeverTruncate() {
        for count in [3999, 4000, 4001] {
            let text = String(repeating: "a", count: count)
            #expect(PhoneLookupPolicy.assess(text, source: .explicitText) == (count <= 4000 ? .allowed(text) : .rejected))
        }
        let combined = String(repeating: "e\u{301}", count: 4000)
        #expect(PhoneLookupPolicy.assess(combined, source: .explicitText) == .allowed(combined))
        // One grapheme can carry many scalars: bytes are bounded before normalization or citation stripping.
        let giant = "a" + String(repeating: "\u{301}", count: 33_000) + "\n\nTitle. Kindle Edition."
        #expect(PhoneLookupPolicy.assess(giant, source: .clipboard) == .rejected)
        #expect(PhoneLookupPolicy.assess(String(repeating: "界", count: 4001), source: .shareExtension) == .rejected)
    }

    @Test func explicitTextAndWhitespaceDoNotReadClipboard() {
        var reads = 0
        let clipboard = { reads += 1; return "copied" as String? }
        #expect(PhoneLookupPolicy.resolveInput("explicit", clipboard: clipboard) == .allowed("explicit"))
        #expect(PhoneLookupPolicy.resolveInput(" \n ", clipboard: clipboard) == .empty)
        #expect(reads == 0)
        #expect(PhoneLookupPolicy.resolveInput(nil, clipboard: clipboard) == .allowed("copied"))
        #expect(reads == 1)
        #expect(PhoneLookupPolicy.resolveInput("", clipboard: clipboard) == .allowed("copied"))
        #expect(reads == 2)
    }

    @Test func explicitAndSharedContentStillHaveHardLimitsButNoAutomaticConfirmation() {
        for source in [PhoneLookupSource.explicitText, .shareExtension] {
            #expect(PhoneLookupPolicy.assess("123456", source: source) == .allowed("123456"))
        }
        #expect(PhoneLookupPolicy.assess("***", source: .screenshotClipboard) == .confirmationRequired("***", .nonLexical))
        #expect(PhoneLookupPolicy.assess(" ", source: .clipboard) == .empty)
    }

    @Test func privacyDefaultsAndUntrustedSettingsFailClosed() throws {
        let name = "PhonePolicyTests.\(UUID())"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        for source in [PhoneLookupSource.clipboard, .screenshotClipboard] {
            #expect(PhoneLookupOptions.defaults(for: source, store: store) == .localOnly)
            store.set(true, forKey: PhoneLookupPolicy.allowNetworkKey)
            #expect(PhoneLookupOptions.defaults(for: source, store: store).allowsNetwork)
            #expect(!PhoneLookupOptions.defaults(for: source, store: store).recordsHistory)
            store.set(true, forKey: PhoneLookupPolicy.recordHistoryKey)
            #expect(PhoneLookupOptions.defaults(for: source, store: store).recordsHistory)
            #expect(PhoneLookupOptions.defaults(for: source, store: store, trustedSettings: false) == .localOnly)
            // Enabling ordinary network use never bypasses independent risk assessment.
            #expect(PhoneLookupPolicy.assess("123456", source: source) == .confirmationRequired("123456", .numeric))
            store.removePersistentDomain(forName: name)
        }
        #expect(PhoneLookupOptions.defaults(for: .explicitText, store: store).recordsHistory)
        #expect(PhoneLookupOptions.defaults(for: .shareExtension, store: store).allowsNetwork)
        #expect(!PhoneLookupOptions.localOnly.allowsNetwork && !PhoneLookupOptions.localOnly.recordsHistory)
    }

    @Test func oversizedImageDimensionsAndPixelOverflowAreRejected() {
        #expect(PhoneLookupPolicy.acceptsImageDimensions(width: 8000, height: 5000))
        #expect(!PhoneLookupPolicy.acceptsImageDimensions(width: 8001, height: 5000))
        #expect(!PhoneLookupPolicy.acceptsImageDimensions(width: Int.max, height: 2))
        #expect(!PhoneLookupPolicy.acceptsImageDimensions(width: 0, height: 1))
        #expect(!PhoneLookupPolicy.acceptsImageDimensions(width: 1, height: -1))
        #expect(PhoneLookupPolicy.screenshotByteLimit == 20 * 1024 * 1024)
        #expect(PhoneLookupPolicy.screenshotMaxDimension == 3072)
    }

    @Test func cancelledBeforeOCRDoesNotRunRecognition() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await PhoneLookupPolicy.ocrWorker(cancelRecognition: {}) {
                Issue.record("Pre-cancelled OCR must not run")
                return true
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func cancellationAfterRecognitionRejectsEvenZeroCandidates() async {
        let cancellation = ScreenText.VisionCancellation()
        let ready = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let task = Task {
            let candidates: [Int] = try await PhoneLookupPolicy.ocrWorker(cancelRecognition: {
                cancellation.cancel()
                release.signal()
            }) {
                #expect(!Thread.isMainThread)
                ready.continuation.yield(())
                _ = release.wait(timeout: .now() + 5)
                // Mimic a synchronous recognizer returning normally even after VNRequest.cancel().
                return []
            }
            Issue.record("Cancelled OCR reached candidate selection or lookup: \(candidates.count)")
            return candidates
        }
        for await _ in ready.stream { break }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(cancellation.isCancelled)
        ready.continuation.finish()
    }

    @Test func excerptKeepsComposedCharactersAndOriginalTarget() throws {
        let sentence = String(repeating: "👩🏽‍💻", count: 15) + " word " + String(repeating: "e\u{301}", count: 60)
        let context = try #require(SentenceContext.locating("word", in: sentence))
        let target = context.target
        let excerpt = PhoneLookupPolicy.excerpt(context)
        #expect(excerpt.contains("word"))
        #expect(!excerpt.contains("\u{FFFD}"))
        #expect(context.target == target)
        #expect(!excerpt.unicodeScalars.dropFirst().starts(with: ["\u{301}"]))
    }

    @Test func candidateDialogReportsTotalAndShownCounts() {
        #expect(PhoneLookupPolicy.candidateDialog(total: 2).contains("2 句"))
        #expect(!PhoneLookupPolicy.candidateDialog(total: 5).contains("前"))
        #expect(PhoneLookupPolicy.candidateDialog(total: 8).contains("8 句"))
        #expect(PhoneLookupPolicy.candidateDialog(total: 8).contains("前 5 句"))
    }
}
