import Foundation
import Testing
@testable import Dict

struct LookupTimingTests {
    @Test func rejectsContentAndKeepsOnlyFirstMonotonicMilestone() {
        let secret = "PRIVATE sentence /tmp/token password"
        let timing = LookupTiming(secret)
        timing.mark(secret)
        timing.mark("lookupStarted")
        let first = timing.milliseconds["lookupStarted"]
        timing.mark("lookupStarted")
        #expect(timing.milliseconds["lookupStarted"] == first)
        timing.finish(secret)
        timing.finish("applied")
        let summary = timing.summary
        timing.mark("failed")
        timing.finish("cancelled")
        #expect(timing.summary == summary)
        #expect(timing.milliseconds["applied"]! >= first!)
        #expect(!summary.contains(secret))
        #expect(!LookupTiming.diagnostics.contains(secret))
        #expect(LookupTiming("Codex private-model private-effort").label == "Codex")
    }

    @Test func boundedAndThreadSafe() {
        DispatchQueue.concurrentPerform(iterations: 100) { _ in
            let timing = LookupTiming("translation")
            timing.mark("firstOutput")
            timing.finish("complete")
        }
        #expect(LookupTiming.diagnostics.split(separator: "\n").count <= 20)
    }
}

@MainActor struct LookupModelTimingTests {
    @Test func translationMeasuresDisplayedOutputAndAppliedResult() async {
        let model = LookupModel()
        model.services = LookupServices(dictionary: { _ in .notFound(suggestions: []) }, transports: .fake(stream: { _ in chunks(["私密译文"]) }),
                                        gather: { _, _ in ([], nil, [], nil, []) }, autoPlay: { false })
        defer { model.cancel() }
        model.lookup("This is a private sentence.")
        let timing = model.translationTiming
        #expect(await eventually { !model.translating })
        #expect(timing?.milliseconds["lookupStarted"] != nil)
        #expect(timing?.milliseconds["translationStarted"] != nil)
        #expect(timing?.milliseconds["firstOutput"] != nil)
        #expect(timing?.milliseconds["applied"] != nil)
        #expect(timing?.summary.contains("私密") == false)
    }

    @Test func failureStoresOnlyFixedOutcomeNotErrorText() async {
        let model = LookupModel()
        model.services = LookupServices(dictionary: { _ in .notFound(suggestions: []) },
                                        transports: .fake(stream: { _ in failing(MWError.timeout) }),
                                        gather: { _, _ in ([], nil, [], nil, []) }, engines: { [.claudeCode] }, autoPlay: { false })
        defer { model.cancel() }
        model.lookup("This is a private sentence.")
        let timing = model.translationTiming
        #expect(await eventually { !model.translating })
        #expect(timing?.milliseconds["failed"] != nil)
        #expect(timing?.milliseconds["applied"] == nil)
    }

    @Test func cancellationIsTerminalEvenWhenOldWorkFinishes() async {
        let model = LookupModel()
        model.services = LookupServices(dictionary: { _ in .notFound(suggestions: []) }, transports: .fake(stream: { _ in
            AsyncThrowingStream { _ in }
        }), gather: { _, _ in ([], nil, [], nil, []) }, autoPlay: { false })
        model.lookup("This is a private sentence.")
        let timing = model.translationTiming
        model.cancel()
        #expect(timing?.milliseconds["cancelled"] != nil)
        #expect(timing?.milliseconds["applied"] == nil)
    }

    @Test func queuedOldExplanationCannotFinishNewLookupTiming() async throws {
        let model = LookupModel()
        var continuation: AsyncThrowingStream<String, Error>.Continuation?
        model.services = LookupServices(dictionary: { _ in .notFound(suggestions: []) }, transports: .fake(stream: { _ in
            AsyncThrowingStream { continuation = $0 }
        }), gather: { _, _ in ([], nil, [], nil, []) }, autoPlay: { false })
        defer { model.cancel() }
        model.lookup("This is the first sentence.")
        let old = try #require(model.translationTiming)
        model.lookup("This is the second sentence.")
        let current = try #require(model.translationTiming)
        #expect(await eventually { continuation != nil })
        #expect(old.milliseconds["cancelled"] != nil)
        #expect(current.milliseconds["cancelled"] == nil)
        continuation?.yield("译文")
        continuation?.finish()
        #expect(await eventually { !model.translating })
        #expect(current.milliseconds["firstOutput"] != nil)
        #expect(current.milliseconds["applied"] != nil)
        #expect(current.milliseconds["cancelled"] == nil)
    }

    @Test func contextMeasuresPreparationAndValidatedApplication() async throws {
        let model = LookupModel()
        var transports = ModelTransports.fake()
        transports.structuredStream = { _, _, user, _ in
            AsyncThrowingStream { continuation in
                Task {
                    _ = try await user()
                    continuation.yield(#"{"status":"no_fit","chosen":0,"meaning_zh":"记录","sentence_zh":"保留记录。"}"#)
                    continuation.finish()
                }
            }
        }
        model.services = LookupServices(dictionary: { _ in .notFound(suggestions: []) }, transports: transports,
                                        gather: { _, _ in ([], nil, [], nil, []) }, autoPlay: { false })
        defer { model.cancel() }
        model.lookup("record", context: try #require(SentenceContext.locating("record", in: "Keep a record of it.")))
        let timing = model.contextTiming
        #expect(await eventually { if case .result = model.contextState { return true }; return false })
        for stage in ["lookupStarted", "contextStarted", "preparationStarted", "gatherStarted", "gatherComplete",
                      "readingsStarted", "readingsComplete", "snapshotFrozen", "firstMeaning", "validated", "applied"] {
            #expect(timing?.milliseconds[stage] != nil, "missing \(stage)")
        }
    }
}
