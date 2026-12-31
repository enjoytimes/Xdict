import Foundation
import Testing
@testable import Dict

@MainActor
struct ContextCandidatePreparationTests {
    private let answer = #"{"status":"no_fit","chosen":0,"meaning_zh":"记录","sentence_zh":"记录下来。","reading":1}"#
    private var context: SentenceContext { SentenceContext.locating("record", in: "Please record this.")! }
    private var sense: Sense { ContextPronunciationTests().sense("v.") }
    private var reading: Pronunciation { ContextPronunciationTests().verb }
    // Success-path tests verify evidence, not scheduler latency. Other suites can hold MainActor for seconds.
    private let nonExpiringPreparationBudget: TimeInterval = 60

    @Test(arguments: ["take off", "take\u{00a0}off", "take\noff"])
    func phraseDoesNotPrepareUnusedReadings(selected: String) async throws {
        let context = SentenceContext.locating(selected, in: "The plane will \(selected) soon.")!
        let answer = ["status": "no_fit", "chosen": 0, "meaning_zh": "起飞", "sentence_zh": "飞机很快会起飞。"] as [String: Any]
        _ = try await ContextSenses.choose(selected, in: context, model: "test", engines: [.claudeCode],
            transports: .fake(structured: { _, _ in answer }), gather: { _, _ in ([], nil, [], nil, []) },
            readings: { _ in Issue.record("A phrase has no selectable word reading"); return [] },
            candidatePreparationTimeout: nonExpiringPreparationBudget, onEngine: { _ in })
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func aSlowGatherOrReadingFreezesReadyEvidenceAcrossFallback(slowGather: Bool) async throws {
        let gate = Gate(), finished = Gate(), published = Gate(), prompts = Recorder(), local = Recorder()
        let expiry = ContextSenses.PreparationExpiry(onPublication: { Task { await published.open() } })
        let expire = Task { await published.wait(); expiry.expire() }
        defer { expire.cancel() }
        let answer = answer, sense = sense, reading = reading, otherReading = ContextPronunciationTests().noun
        let transports = ModelTransports.fake(structured: { _, user in
            prompts.add(user)
            // Arrive after the timeout but before validation/fallback: this evidence must stay excluded.
            await gate.open()
            await finished.wait()
            throw MWError.timeout
        }, local: { _ in chunks([answer]) }, localCalls: local)
        let chosen = try await ContextSenses.choose("record", in: context, model: "test", engines: [.claudeCode, .local],
            transports: transports, gather: { _, _ in
                if slowGather { await gate.wait() }
                if slowGather { await finished.open() }
                return ([sense], "v.", [], "late-base", ["record"])
            }, readings: { _ in
                if !slowGather { await gate.wait(); await finished.open() }
                return [reading, otherReading]
            }, preparationExpiry: expiry, onEngine: { _ in })
        // Expiry follows the fast producer's actual publication, independent of scheduling or wall time.
        // Only inference opens the slow producer's gate, proving expiry does not wait for both.
        #expect(prompts.all.count == 1 && local.all == prompts.all)
        let prompt = try #require(prompts.all.first)
        let request = try #require(JSONSerialization.jsonObject(with: Data(prompt.utf8)) as? [String: Any])
        #expect((request["candidates"] as? [Any])?.count == (slowGather ? 0 : 1))
        #expect((request["readings"] as? [Any] ?? []).count == (slowGather ? 2 : 0))
        #expect((request["derived_from"] as? String) == (slowGather ? nil : "late-base"))
        #expect(chosen.candidates == (slowGather ? [] : [sense]))
        #expect(chosen.result.hadCandidates == !slowGather)
        #expect(chosen.result.derivedFrom == (slowGather ? nil : "late-base"))
        #expect(chosen.result.reading == (slowGather ? reading : nil))
        #expect(chosen.result.emptyReason == (slowGather ? "词典候选准备超时，以下为模型解释" : nil))
    }

    @Test func preparationBudgetsFavorQuickOfflineAndUsefulOnlineEvidence() {
        #expect(ContextSenses.preparationBudget(isOffline: true) == 0.25)
        #expect(ContextSenses.preparationBudget(isOffline: false) == 8)
    }

    @Test func connectivityIsObservedOnceForBudgetAndRoute() async throws {
        let observations = Recorder(), calls = Recorder(), answer = answer
        var transports = ModelTransports.fake(structured: { _, _ in
            calls.add("remote")
            throw MWError.timeout
        })
        transports.isOffline = {
            await Task.yield()
            observations.add("observed")
            return observations.all.count == 1
        }
        transports.offlineLocal = { _, _, _, _ in
            calls.add("offline")
            return chunks([answer])
        }
        _ = try await ContextSenses.choose("record", in: context, model: "test", engines: [.claudeCode],
            transports: transports, gather: { _, _ in ([], nil, [], nil, []) }, onEngine: { _ in })
        #expect(observations.all == ["observed"])
        #expect(calls.all == ["offline"])
    }

    @Test func transportSnapshotIsResolvedOnceBeforeConnectivityAndNotResnapshotted() async throws {
        let calls = Recorder(), answer = answer
        var frozen = ModelTransports.fake(structured: { _, _ in
            calls.add("remote")
            throw MWError.timeout
        })
        frozen.isOffline = { calls.add("snapshot-connectivity"); return true }
        frozen.offlineLocal = { _, _, _, _ in
            calls.add("snapshot-offline")
            return chunks([answer])
        }
        frozen.snapshot = {
            calls.add("unexpected-second-snapshot")
            return .fake(structured: { _, _ in throw MWError.timeout })
        }
        let resolved = frozen
        var original = ModelTransports.fake(structured: { _, _ in throw MWError.timeout })
        original.isOffline = { calls.add("original-connectivity"); return false }
        original.snapshot = { calls.add("snapshot"); return resolved }
        _ = try await ContextSenses.choose("record", in: context, model: "test", engines: [.claudeCode],
            transports: original, gather: { _, _ in
                calls.add("gather")
                return ([], nil, [], nil, [])
            }, onEngine: { _ in })
        #expect(calls.all == ["snapshot", "snapshot-connectivity", "gather", "snapshot-offline"])
    }

    @Test func readyEvidenceStillMatchesAndSelectsItsReading() async throws {
        let sense = sense, reading = reading, otherReading = ContextPronunciationTests().noun
        let result = try await ContextSenses.choose("record", in: context, model: "test", engines: [.claudeCode],
            transports: .fake(structured: { _, _ in
                ["status": "matched", "chosen": 1, "meaning_zh": "记录", "sentence_zh": "记录下来。", "reading": 1]
            }), gather: { _, _ in ([sense], "v.", [], nil, ["record"]) }, readings: { _ in [reading, otherReading] },
            candidatePreparationTimeout: nonExpiringPreparationBudget, onEngine: { _ in })
        #expect(result.candidates == [sense])
        #expect(result.result.chosen == sense && result.result.hadCandidates)
        #expect(result.result.reading == reading && result.result.emptyReason == nil)
    }

    @Test func aRealDictionaryMissIsNotReportedAsATimeout() async throws {
        let result = try await ContextSenses.choose("record", in: context, model: "test", engines: [.claudeCode],
            transports: .fake(structured: { _, _ in
                ["status": "no_fit", "chosen": 0, "meaning_zh": "记录", "sentence_zh": "记录下来。"]
            }), gather: { _, _ in ([], nil, [], nil, []) }, candidatePreparationTimeout: nonExpiringPreparationBudget, onEngine: { _ in })
        #expect(result.candidates.isEmpty && !result.result.hadCandidates)
        #expect(result.result.emptyReason == ContextSenses.emptyReason(hasKeys: MerriamWebster.hasAPIKey, failure: nil))
        #expect(result.result.emptyReason?.contains("超时") != true)
    }

    @Test(arguments: [true, false])
    func cancellationStopsWaitingWithoutInferenceOrFallback(slowGather: Bool) async throws {
        let gate = Gate(), started = Gate(), calls = Recorder(), local = Recorder()
        let expiry = ContextSenses.PreparationExpiry()
        let task = Task {
            try await ContextSenses.choose("record", in: context, model: "test", engines: [.claudeCode, .local],
                transports: .fake(structured: { _, _ in calls.add("inference"); throw MWError.timeout }, localCalls: local),
                gather: { _, _ in
                    if slowGather { await started.open(); await gate.wait() }
                    return ([], nil, [], nil, [])
                }, readings: { _ in
                    if !slowGather { await started.open(); await gate.wait() }
                    return []
                }, preparationExpiry: expiry, onEngine: { _ in })
        }
        await started.wait()
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        await gate.open()
        #expect(calls.all.isEmpty && local.all.isEmpty)
    }

    @Test func timeoutLeavesSharedDictionaryFetchAliveAndCacheable() async throws {
        let gate = Gate(), started = Gate(), fetches = Recorder()
        let cache = MWRawCache { _, _, _ in
            fetches.add("fetch")
            await started.open()
            await gate.wait()
            fetches.add(Task.isCancelled ? "cancelled" : "finished")
            return []
        }
        let selection = Task {
            try await ContextSenses.choose("record", in: context, model: "test", engines: [.claudeCode],
                transports: .fake(structured: { _, _ in
                    ["status": "no_fit", "chosen": 0, "meaning_zh": "记录", "sentence_zh": "记录下来。"]
                }), gather: { _, _ in
                    _ = try? await cache.entries(for: "record", reference: .collegiate, key: "test")
                    return ([], nil, [], nil, ["record"])
                }, candidatePreparationTimeout: 0.05, onEngine: { _ in })
        }
        await started.wait()
        let result = try await selection.value
        #expect(result.result.emptyReason?.contains("准备超时") == true)
        // The dictionary pane joins the same fetch after contextual selection has already timed out.
        let pane = Task { try await cache.entries(for: "record", reference: .collegiate, key: "test") }
        await gate.open()
        _ = try await pane.value
        _ = try await cache.entries(for: "record", reference: .collegiate, key: "test")
        #expect(fetches.all == ["fetch", "finished"])
    }
}
