import Foundation
import Testing
@testable import Dict

@MainActor
struct ContextCandidateGatheringTests {
    private struct Provider: ReferenceProvider {
        let source: ReferenceSource = .apple
        var phrase = "break the ice"
        var providesBadges: Bool { false }
        func isWord(_ word: String) -> Bool { true }
        @MainActor func resolve(_ word: String) -> (entry: ECDictEntry?, lemma: String?) { (nil, nil) }
        @MainActor func lookup(_ word: String) -> ECDictEntry? { nil }
        @MainActor func hasPhrase(_ phrase: String) -> Bool { phrase == self.phrase }
        @MainActor func phraseTemplates(containing forms: [String]) -> [String] { [] }
    }

    @MainActor private final class Gate {
        var opened = false
        var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if opened { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func open() {
            opened = true
            let waiting = waiters
            waiters.removeAll()
            waiting.forEach { $0.resume() }
        }
    }

    private func entry(_ word: String, text: String) -> [[String: Any]] {
        [["meta": ["id": word], "hwi": ["hw": word], "fl": "verb",
          "def": [["sseq": [[["sense", ["dt": [["text", "{bc}" + text]]]]]]]]]]
    }

    /// A covered phrase's unused Collegiate fetch used to hold up the whole gather. No deadline or
    /// evidence truncation is needed now: the word's run-on supplies exactly the same phrase sense.
    @Test(.timeLimit(.minutes(1))) func coveredSpeculationDoesNotBlockCompleteEvidence() async throws {
        let blocked = Gate(), started = Gate()
        let context = try #require(SentenceContext.locating("break", in: "They break the ice."))
        var word = entry("break", text: "to separate into pieces")
        word[0]["dros"] = [["drp": "break the ice", "def": [["sseq": [[["sense", ["dt": [["text", "{bc}to help people relax"]]]]]]]]]]
        var completedBeforeRelease = false
        var pins: [ReferenceSource] = []
        // Only a safety escape for a regressed implementation; success never waits on the clock.
        let escape = Task {
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { blocked.open() }
        }
        defer { escape.cancel(); blocked.open() }
        let result = await Reference.pinned(Provider()) {
            await ContextSenses.candidates(for: "break", in: context, fetch: { query, reference in
                pins.append(Reference.current.source)
                if query == "break the ice", reference == .collegiate {
                    started.open()
                    await blocked.wait()
                }
                if query == "break" {
                    await started.wait()
                    return word
                }
                return []
            })
        }
        completedBeforeRelease = !blocked.opened
        blocked.open()
        #expect(completedBeforeRelease)
        #expect(result.senses.map(\.text) == ["to separate into pieces", "to help people relax"])
        #expect(result.senses.map(\.isPhrase) == [false, true])
        #expect(result.collegiate.map(\.text) == ["to separate into pieces"])
        #expect(result.forms == ["break"])
        #expect(pins.allSatisfy { $0 == .apple })
    }

    @Test(.timeLimit(.minutes(1))) func neededSlowPhraseIsStillIncludedAndLearnersWins() async throws {
        let gate = Gate(), started = Gate()
        let context = try #require(SentenceContext.locating("break", in: "They break the ice."))
        var returned = false
        let gather = Task {
            await Reference.pinned(Provider()) {
                await ContextSenses.candidates(for: "break", in: context, fetch: { query, reference in
                    if query == "break the ice", reference == .learners {
                        started.open()
                        await gate.wait()
                        return entry(query, text: "learner phrase")
                    }
                    return entry(query, text: reference == .learners ? "learner word" : "college word")
                })
            }
        }
        let observer = Task { let value = await gather.value; returned = true; return value }
        await started.wait()
        #expect(!returned)
        gate.open()
        let result = await observer.value
        #expect(result.senses.map(\.text) == ["learner word", "learner phrase"])
        #expect(result.collegiate.map(\.text) == ["college word"])
    }

    @Test(.timeLimit(.minutes(1))) func discoveredBaseStartsBeforeUnrelatedPhraseFinishes() async throws {
        let baseStarted = Gate(), phraseStarted = Gate(), release = Gate()
        let context = try #require(SentenceContext.locating("regularization", in: "Try regularization now."))
        var redirect = entry("regularize", text: "to make regular")
        redirect[0]["uros"] = [["ure": "reg*u*lar*i*za*tion", "fl": "noun"]]
        let escape = Task {
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { release.open(); baseStarted.open() }
        }
        defer { escape.cancel(); release.open() }
        var overlapped = false
        let gather = Task {
            await Reference.pinned(Provider(phrase: "regularization now")) {
                await ContextSenses.candidates(for: "regularization", in: context, fetch: { query, _ in
                    if query == "regularization now" {
                        phraseStarted.open()
                        await release.wait()
                        return entry(query, text: "phrase")
                    }
                    if query == "regularization" { await phraseStarted.wait(); return redirect }
                    if query == "regularize" { overlapped = !release.opened; baseStarted.open() }
                    return entry(query, text: "to make regular")
                })
            }
        }
        await baseStarted.wait()
        #expect(overlapped)
        release.open()
        let result = await gather.value
        #expect(result.derivedFrom == "regularize")
        #expect(result.forms == ["regularization", "regularize"])
        #expect(result.senses.map(\.text) == ["to make regular", "phrase"])
    }

    @Test(.timeLimit(.minutes(1))) func cancellationDoesNotCancelCacheOwnedFetches() async throws {
        let started = Gate(), release = Gate()
        var fetches = 0
        let cache = MWRawCache { _, _, _ in
            await MainActor.run { fetches += 1; started.open() }
            await release.wait()
            return []
        }
        let context = try #require(SentenceContext.locating("break", in: "They break."))
        let gather = Task {
            await Reference.pinned(Provider()) {
                await ContextSenses.candidates(for: "break", in: context, fetch: { query, reference in
                    let values = try? await cache.entries(for: query, reference: reference, key: "test")
                    return values?.compactMap { $0 as? [String: Any] } ?? []
                })
            }
        }
        await started.wait()
        gather.cancel()
        release.open()
        _ = await gather.value
        _ = try await cache.entries(for: "break", reference: .learners, key: "test")
        _ = try await cache.entries(for: "break", reference: .collegiate, key: "test")
        #expect(fetches == 2)
    }

    @Test func noAvailableEntriesPreservesEmptyEvidenceAndQueriedForms() async throws {
        let context = try #require(SentenceContext.locating("break", in: "They break the ice."))
        let result = await Reference.pinned(Provider()) {
            // The production no-key guard returns [] without requesting the network; inject that boundary.
            await ContextSenses.candidates(for: "break", in: context, fetch: { _, _ in [] })
        }
        #expect(result.senses.isEmpty)
        #expect(result.collegiate.isEmpty)
        #expect(result.derivedFrom == nil)
        #expect(result.forms == ["break"])
    }

    @Test func aFailedWarmupIsRetriedRatherThanTreatedAsCachedAbsence() async throws {
        let context = try #require(SentenceContext.locating("break", in: "They break."))
        var calls: [String: Int] = [:]
        let result = await Reference.pinned(Provider()) {
            await ContextSenses.candidates(for: "break", in: context, fetch: { query, reference in
                let key = reference.rawValue + ":" + query
                calls[key, default: 0] += 1
                return calls[key] == 1 ? [] : entry(query, text: reference == .learners ? "learner" : "college")
            })
        }
        #expect(result.senses.map(\.text) == ["learner"])
        #expect(result.collegiate.map(\.text) == ["college"])
        #expect(calls.values.allSatisfy { $0 == 2 })
    }

    @Test func truncatedSentenceStillIncludesPhraseCandidateAndClearUnmatchedCopy() async throws {
        let sentence = "Ever since the Dartmouth workshop, artificial intelligence pioneers had wrestled with this conundrum, which philosophers termed the"
        let located = try #require(SentenceContext.locating("intelligence", in: sentence))
        let truncated = SentenceContext(sentence: located.sentence, target: located.target, complete: false)

        let result = await Reference.pinned(Provider(phrase: "artificial intelligence")) {
            await ContextSenses.candidates(for: "intelligence", in: truncated, fetch: { query, reference in
                guard reference == .learners else { return [] }
                if query == "artificial intelligence" {
                    return [self.entry("artificial intelligence", text: "an area of computer science that deals with giving machines the ability to seem like they have human intelligence")].flatMap { $0 }
                }
                if query == "intelligence" {
                    return self.entry("intelligence", text: "the ability to learn or understand things")
                }
                return []
            })
        }
        #expect(result.senses.contains { $0.isPhrase && $0.headword == "artificial intelligence" })

        let req = SenseSelection.request(context: truncated, candidates: result.senses)
        #expect(req.user.contains("\"sentence_complete\":false"))
        #expect(SenseSelection.system.contains("artificial intelligence"))

        var noCand = ContextResult(status: .noFit, chosen: nil, meaningZh: "人工智能", sentenceZh: "译文")
        noCand.hadCandidates = false
        #expect(noCand.unmatchedBanner == "词典未收录此义，以下为模型解释")
        #expect(noCand.candidateListTitle(count: 10) == "查看候选义项（10）")

        let noFit = ContextResult(status: .noFit, chosen: nil, meaningZh: "人工智能", sentenceZh: "译文")
        #expect(noFit.unmatchedBanner == "本次候选中未找到合适义项，以下为模型解释")

        let insufficient = ContextResult(status: .insufficientContext, chosen: nil, meaningZh: "人工智能", sentenceZh: "译文")
        #expect(insufficient.unmatchedBanner == "上下文不足，未确认词典义项，以下为模型参考解释")

        let ambiguous = ContextResult(status: .ambiguous, chosen: nil, meaningZh: "智能", sentenceZh: "译文")
        #expect(ambiguous.unmatchedBanner == "无法确定本句词义：有两个以上的义项都说得通，以下为模型解释")

        let matched = ContextResult(status: .matched, chosen: result.senses.first, meaningZh: "人工智能", sentenceZh: "译文")
        #expect(matched.candidateListTitle(count: 10) == "选错了？其他候选义项（10）")
    }
}
