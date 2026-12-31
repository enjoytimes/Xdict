import Foundation
import Testing
@testable import Dict

@MainActor
struct HistoryLookupWriterTests_Observer {
    private func model() -> LookupModel {
        let model = LookupModel()
        model.services = LookupServices(dictionary: { _ in .notFound(suggestions: []) }, transports: .fake(),
                                        gather: { _, _ in ([], nil, [], nil, []) }, engines: { [] },
                                        autoPlay: { false }, hasDictionaryKey: { true })
        return model
    }

    @Test func coalescingPreservesAnsweredContextTranslationsAndCompleteExplanation() {
        let answered = HistoryEntry.Context(sentence: "Keep a record.", location: 7, length: 6,
                                           meaningZh: "synthetic meaning")
        var earlier = LookupSnapshot(headword: "record", definitionTranslations: ["a": "A", "b": "B"],
                                     explanation: "complete", explanationTitle: "original", context: answered)
        earlier.coalesce(LookupSnapshot(definitionTranslations: ["b": "new B"],
                                        explanation: "partial\n\n（未完：生成被中断）",
                                        context: HistoryEntry.Context(sentence: answered.sentence, location: 7, length: 6)))
        #expect(earlier.context == answered)
        #expect(earlier.explanation == "complete" && earlier.explanationTitle == "original")
        #expect(earlier.headword == "record" && earlier.definitionTranslations == ["a": "A", "b": "new B"])
        earlier.coalesce(LookupSnapshot(explanation: "new complete"))
        #expect(earlier.explanation == "new complete")
    }

    @Test func synchronousStoreAndObserverAreMutuallyExclusive() {
        let temp = TemporaryDirectory()
        let store = HistoryStore(url: temp.url.appendingPathComponent("history.sqlite"))
        let model = model()
        model.history = store
        model.onHistoryRecord = { _, _ in }
        #expect(model.history == nil && model.onHistoryRecord != nil)
        model.history = store
        #expect(model.history === store && model.onHistoryRecord == nil)
    }

    @Test func snapshotsKeepRequestIdentityAndNeverWriteTheSynchronousStore() throws {
        let temp = TemporaryDirectory()
        let store = HistoryStore(url: temp.url.appendingPathComponent("history.sqlite"))
        let model = model()
        defer { model.cancel() }
        var received: [(Int, LookupHistoryRecord)] = []
        model.history = store
        model.onHistoryRecord = { received.append(($0, $1)) }
        model.lookup("syntheticobserverword")
        // The callback is emitted only for a valid result, not the empty lookup's start.
        #expect(received.isEmpty)
        model.reference = nil
        model.translation = "synthetic result"
        model.translating = false
        model.saveWhatIsShown()
        model.saveWhatIsShown()
        #expect(received.count == 2)
        #expect(received[0].0 == received[1].0 && received[0].0 == model.historyRequestID)
        #expect(received[0].1.query == "syntheticobserverword")
        #expect(model.historyID == nil && store.entries.isEmpty)
        let previous = model.historyRequestID
        // Repeating the same word is still a different lookup, not another snapshot of the first.
        model.lookup("syntheticobserverword")
        model.reference = nil
        model.translation = "new synthetic result"
        model.translating = false
        model.saveWhatIsShown()
        #expect(try #require(received.last).0 != previous)
        #expect(try #require(received.last).1.snapshot.explanation == "new synthetic result")
    }

    @Test func dismissSnapshotIncludesPartialAnswerBeforeCancellation() throws {
        let model = model()
        defer { model.cancel() }
        var received: LookupHistoryRecord?
        model.onHistoryRecord = { _, record in received = record }
        model.lookup("syntheticobserverword")
        model.reference = nil
        model.translation = "partial synthetic result"
        model.translating = true
        model.saveWhatIsShown()
        model.cancel()
        #expect(try #require(received).snapshot.explanation.hasSuffix("（未完：生成被中断）"))
    }
}
