import Foundation
import Testing
@testable import Dict

@MainActor struct LateDictionaryTests {
    private func fixture(autoPlay: Bool = true) -> (LookupModel, Deadline.OneShot<MWResult>, Recorder, Recorder, Recorder) {
        let gate = Deadline.OneShot<MWResult>()
        let spoken = Recorder(), played = Recorder(), explanations = Recorder()
        let model = LookupModel()
        model.services = LookupServices(dictionary: { _ in
            // Shared requests may finish despite cancellation.
            try await withCheckedThrowingContinuation { gate.attach($0) }
        }, transports: .fake(stream: { prompt in explanations.add(prompt); return chunks(["解释"]) }),
           gather: { _, _ in ([], nil, [], nil, []) }, autoPlay: { autoPlay },
           playWord: { played.add($0.absoluteString) }, speakWord: { spoken.add($0) },
           wordLookupTimeout: 0.02, isOffline: { true })
        return (model, gate, spoken, played, explanations)
    }

    private var entry: MWResult {
        .found(MWEntry(headword: "printed", prons: [Pronunciation(headword: "printed", partOfSpeech: "verb",
            transcription: "printed", audioURL: URL(string: "https://example.invalid/printed.mp3"))],
            definitions: [DefinitionGroup(partOfSpeech: "verb", definitions: ["to produce on paper"])]))
    }

    private func wait(_ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(2)
        while !condition(), Date() < end { try await Task.sleep(nanoseconds: 1_000_000) }
        #expect(condition())
    }

    @Test func lateSuccessEnrichesWithoutReplayingOrRewritingFinishedExplanation() async throws {
        let (model, gate, spoken, played, explanations) = fixture()
        defer { gate.resume(.success(entry)); model.cancel() }
        model.lookup("printed")
        try await wait { !model.translating && model.translation == "解释" }
        #expect(spoken.all == ["printed"])
        let title = model.grounding.title
        gate.resume(.success(entry))
        try await wait { model.mwState == .found }
        #expect(model.headword == "printed")
        #expect(model.prons.count == 1)
        #expect(model.definitionSources.count == 1)
        #expect(model.translation == "解释")
        #expect(model.grounding.title == title)
        #expect(explanations.all.count == 1)
        #expect(spoken.all == ["printed"])
        #expect(played.all.isEmpty)
    }

    @Test func lateSuccessDoesNotRestartStreamingExplanation() async throws {
        let (model, gate, spoken, played, explanations) = fixture()
        var stream: AsyncThrowingStream<String, Error>.Continuation?
        model.services.transports = .fake(stream: { prompt in
            explanations.add(prompt)
            return AsyncThrowingStream { stream = $0; $0.yield("开头") }
        })
        defer { stream?.finish(); gate.resume(.success(entry)); model.cancel() }
        model.lookup("printed")
        try await wait { model.translation == "开头" }
        let title = model.grounding.title
        gate.resume(.success(entry))
        try await wait { model.mwState == .found }
        #expect(model.translating)
        #expect(model.translation == "开头")
        #expect(model.grounding.title == title)
        stream?.yield("结尾")
        stream?.finish()
        try await wait { !model.translating }
        #expect(model.translation == "开头结尾")
        #expect(explanations.all.count == 1)
        #expect(spoken.all == ["printed"])
        #expect(played.all.isEmpty)
    }

    @Test func successBeforeDeadlineUsesRecordingAndNeverTimesOut() async throws {
        let (model, gate, spoken, played, explanations) = fixture()
        defer { gate.resume(.success(entry)); model.cancel() }
        model.lookup("printed")
        gate.resume(.success(entry))
        try await wait { model.mwState == .found && !model.translating }
        try await Task.sleep(nanoseconds: 60_000_000)
        #expect(model.mwState == .found)
        #expect(played.all.count == 1)
        #expect(spoken.all.isEmpty)
        #expect(explanations.all.count == 1)
        #expect(model.grounding.title.contains("Merriam-Webster"))
    }

    @Test(arguments: [false, true]) func lateSuccessCannotMutateCancelledOrReplacementLookup(replace: Bool) async throws {
        let (model, gate, spoken, played, _) = fixture()
        defer { gate.resume(.success(entry)); model.cancel() }
        model.lookup("printed")
        try await wait { !spoken.all.isEmpty }
        if replace { model.lookup("") } else { model.cancel() }
        let state = model.mwState, headword = model.headword
        gate.resume(.success(entry))
        try await Task.sleep(nanoseconds: 40_000_000)
        #expect(model.mwState == state)
        #expect(model.headword == headword)
        #expect(model.prons.isEmpty)
        #expect(played.all.isEmpty)
        #expect(spoken.all == ["printed"])
    }

    @Test func sameTextReplacementRejectsOldSuccessWhileNewDictionaryIsLoading() async throws {
        let (model, old, spoken, played, _) = fixture()
        let current = Deadline.OneShot<MWResult>()
        var calls = 0
        model.services.dictionary = { _ in
            calls += 1
            let gate = calls == 1 ? old : current
            return try await withCheckedThrowingContinuation { gate.attach($0) }
        }
        defer { old.resume(.success(entry)); current.resume(.success(entry)); model.cancel() }
        model.lookup("printed")
        try await wait { !spoken.all.isEmpty }
        model.services.wordLookupTimeout = 2
        model.lookup("printed")
        try await wait { calls == 2 }
        old.resume(.success(entry))
        try await Task.sleep(nanoseconds: 30_000_000)
        #expect(model.mwState == .loading)
        #expect(model.prons.isEmpty)
        #expect(played.all.isEmpty)
        current.resume(.success(entry))
        try await wait { model.mwState == .found }
        #expect(played.all.count == 1)
        #expect(spoken.all == ["printed"])
    }

    @Test func lateSuccessHonorsAutoplayOff() async throws {
        let (model, gate, spoken, played, _) = fixture(autoPlay: false)
        defer { gate.resume(.success(entry)); model.cancel() }
        model.lookup("printed")
        try await wait { !model.translating }
        gate.resume(.success(entry))
        try await wait { model.mwState == .found }
        #expect(spoken.all.isEmpty)
        #expect(played.all.isEmpty)
    }

    @Test func lateSuccessUpdatesUnopenedContextExplanationSources() async throws {
        let (model, gate, _, _, explanations) = fixture()
        defer { gate.resume(.success(entry)); model.cancel() }
        model.lookup("printed", context: SentenceContext.locating("printed", in: "They printed the book.")!)
        try await wait { !model.translating }
        #expect(explanations.all.isEmpty)
        gate.resume(.success(entry))
        try await wait { model.mwState == .found }
        model.explainNow()
        try await wait { !model.translating }
        #expect(model.grounding.title.contains("Merriam-Webster"))
        #expect(explanations.all.count == 1)
        #expect(explanations.all.first?.contains("to produce on paper") == true)
    }
}
