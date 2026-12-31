import Foundation
import Testing
@testable import Dict

/// Matches the Stage A test filter while exercising the same capability transform as the iOS factory.
@MainActor
@Suite(.serialized)
struct PhoneLookupPolicyTests_Services {
    private let localOnly = PhoneLookupOptions(allowsNetwork: false, recordsHistory: false, allowsLocalModel: true)

    private final class Calls {
        var dictionary = 0
        var gather = 0
        var readings = 0
        var audio = 0
        var remote = 0
        var local = 0
        var snapshot = 0
        var offline = 0
    }

    private func liveLike(_ calls: Calls, localFails: Bool = false) -> LookupServices {
        var transports = ModelTransports(
            isAvailable: { _ in true },
            stream: { _, _, _ in calls.remote += 1; return chunks(["remote"]) },
            structured: { _, _, _, _ in calls.remote += 1; return [:] },
            local: { _, _, _, _ in
                calls.local += 1
                return localFails ? failing(MWError.timeout) : chunks(["local"])
            },
            isOffline: { calls.offline += 1; return true },
            offlineLocal: { _, _, _, _ in calls.remote += 1; return chunks(["alternate"]) },
            structuredStream: { _, _, _, _ in calls.remote += 1; return chunks(["remote"]) })
        let snapshotValue = transports
        transports.snapshot = { calls.snapshot += 1; return snapshotValue }
        return LookupServices(
            dictionary: { _ in calls.dictionary += 1; return .notFound(suggestions: []) },
            transports: transports,
            gather: { _, _ in calls.gather += 1; return ([], nil, [], nil, []) },
            engines: { [.claudeCode, .local] },
            autoPlay: { true },
            playWord: { _ in calls.audio += 1 },
            speakWord: { _ in calls.audio += 1 },
            readings: { _ in calls.readings += 1; return [] },
            playWordWithFailure: { _, _ in calls.audio += 1 },
            isOffline: { calls.offline += 1; return true },
            wordContrastEnabled: { true },
            allowLocalContrast: { true },
            hasDictionaryKey: { false })
    }

    @Test func localOnlyNeverCallsRemoteCapabilities() async throws {
        let calls = Calls()
        let services = liveLike(calls).restricted(to: localOnly, engines: [.claudeCode, .local])
        _ = try await services.dictionary("test")
        let context = try #require(SentenceContext.locating("test", in: "This is a test sentence."))
        let gathered = await services.gather("test", context)
        #expect(gathered.senses.isEmpty && gathered.collegiate.isEmpty)
        #expect(await services.readings("test").isEmpty)
        let audio = URL(string: "https://example.invalid/audio.mp3")!
        services.playWord(audio)
        services.playWordWithFailure?(audio, {})
        services.speakWord("test")
        #expect(!services.autoPlay() && !services.wordContrastEnabled() && !services.allowLocalContrast())
        #expect(services.hasDictionaryKey())
        #expect(services.engines() == [.local])
        #expect(services.transports.snapshot == nil && services.transports.offlineLocal == nil)
        #expect(try await services.isOffline() == false)
        #expect(try await services.transports.isOffline() == false)
        #expect(calls.dictionary == 0 && calls.gather == 0 && calls.readings == 0)
        #expect(calls.audio == 0 && calls.remote == 0 && calls.snapshot == 0 && calls.offline == 0)
    }

    @Test func directRemoteTransportEntrypointsAreDenied() async {
        let calls = Calls()
        let transport = liveLike(calls).restricted(to: localOnly, engines: [.claudeCode]).transports
        #expect(!transport.isAvailable(.claudeCode))
        await #expect(throws: PhoneLookupServiceError.self) {
            for try await _ in transport.stream(.claudeCode, "system", "user") {}
        }
        await #expect(throws: PhoneLookupServiceError.self) {
            _ = try await transport.structured(.claudeCode, "system", { "user" }, [:])
        }
        await #expect(throws: PhoneLookupServiceError.self) {
            if let stream = transport.structuredStream(.claudeCode, "system", { "user" }, [:]) {
                for try await _ in stream {}
            } else {
                Issue.record("Expected a denied stream, not a live fallback")
            }
        }
        #expect(calls.remote == 0)
    }

    @Test func localOnlySuppressesMisleadingDictionaryKeyPrompt() {
        let calls = Calls()
        let model = LookupModel()
        model.services = liveLike(calls).restricted(to: localOnly, engines: [.claudeCode, .local])
        model.lookup("auditrecordpayload")
        defer { model.cancel() }
        #expect(!model.missingMWKey)
        #expect(calls.dictionary == 0 && calls.remote == 0)
    }

    @Test func localOnlyNeverFallsBackToCloud() async {
        let calls = Calls()
        let services = liveLike(calls, localFails: true).restricted(to: localOnly, engines: [.claudeCode, .local])
        await #expect(throws: MWError.self) {
            try await Explainer.run(system: "system", user: "user", localModel: "local", engines: services.engines(),
                                    transports: services.transports, onEngine: { _ in }, onNote: { _ in }, onChunk: { _ in })
        }
        #expect(calls.local == 1 && calls.remote == 0 && calls.snapshot == 0 && calls.offline == 0)
    }

    @Test func localOnlyStillUsesThePermittedLocalModel() async throws {
        let calls = Calls()
        let services = liveLike(calls).restricted(to: localOnly, engines: [.claudeCode])
        var answer = ""
        try await Explainer.run(system: "system", user: "user", localModel: "local", engines: services.engines(),
                                transports: services.transports, onEngine: { _ in }, onNote: { _ in }, onChunk: { answer += $0 })
        #expect(answer == "local" && calls.local == 1 && calls.remote == 0)
    }

    @Test func disabledLocalModelCannotBeReachedViaOfflineRouting() async {
        let calls = Calls()
        let options = PhoneLookupOptions(allowsNetwork: true, recordsHistory: false, allowsLocalModel: false)
        let services = liveLike(calls).restricted(to: options, engines: [.local, .claudeCode])
        #expect(services.engines() == [.claudeCode])
        #expect(!services.transports.isAvailable(.local) && services.transports.offlineLocal == nil)
        await #expect(throws: PhoneLookupServiceError.self) {
            for try await _ in services.transports.local("local", "system", "user", nil) {}
        }
        #expect(calls.local == 0)
    }

    @Test func runtimeRecognizesOnlyTheExtensionBundle() {
        #expect(PhoneRuntime(bundleURL: URL(fileURLWithPath: "/Fixture.app")) == .application)
        #expect(PhoneRuntime(bundleURL: URL(fileURLWithPath: "/Fixture.app/PlugIns/Lookup.appex")) == .actionExtension)
    }

    @Test func constrainedEnginesExcludeLocalModelWithoutSelectingAnotherProvider() {
        let calls = Calls()
        let options = PhoneLookupOptions(allowsNetwork: true, recordsHistory: true, allowsLocalModel: true)
        let services = liveLike(calls).restricted(to: options, engines: [.openAI, .local], runtime: .actionExtension)
        #expect(services.engines() == [.openAI])
        #expect(services.explanationUnavailable() == nil)
        #expect(!services.transports.isAvailable(.local))
        #expect(!services.allowLocalContrast())
        #expect(services.transports.snapshot == nil && services.transports.offlineLocal == nil)
        #expect(calls.local == 0 && calls.remote == 0)
    }

    @Test func extensionLocalTransportEntrypointsAreExplicitlyDenied() async {
        let calls = Calls()
        let options = PhoneLookupOptions(allowsNetwork: true, recordsHistory: true, allowsLocalModel: true)
        let services = liveLike(calls).restricted(to: options, engines: [.openAI, .local], runtime: .actionExtension)
        let transport = services.transports
        func check(_ operation: () async throws -> Void) async {
            do {
                try await operation()
                Issue.record("Expected the extension local-model restriction")
            } catch let error as PhoneLookupServiceError {
                guard case .localUnavailableInExtension = error else {
                    Issue.record("Expected localUnavailableInExtension, got \(error)")
                    return
                }
            } catch { Issue.record("Unexpected error: \(error)") }
        }
        await check { for try await _ in transport.local("local", "system", "user", nil) {} }
        await check { for try await _ in transport.stream(.local, "system", "user") {} }
        await check { _ = try await transport.structured(.local, "system", { "user" }, [:]) }
        await check {
            let denied = transport.structuredStream(.local, "system", { "user" }, [:])
            let stream = try #require(denied)
            for try await _ in stream {}
        }
        #expect(calls.local == 0 && calls.remote == 0)
    }

    @Test func extensionRemoteFailureNeverFallsBackToLocal() async {
        let calls = Calls()
        var base = liveLike(calls)
        base.transports.snapshot = nil
        base.transports.stream = { _, _, _ in calls.remote += 1; return failing(MWError.timeout) }
        let options = PhoneLookupOptions(allowsNetwork: true, recordsHistory: true, allowsLocalModel: true)
        let services = base.restricted(to: options, engines: [.openAI, .local], runtime: .actionExtension)
        await #expect(throws: MWError.self) {
            try await Explainer.run(system: "system", user: "user", localModel: "local", engines: services.engines(),
                                    transports: services.transports, onEngine: { _ in }, onNote: { _ in }, onChunk: { _ in })
        }
        #expect(calls.remote == 1 && calls.local == 0 && calls.offline == 0)
    }

    @Test func localOnlyExtensionDoesNotSelectCloudAndShowsClearFailure() async throws {
        let calls = Calls()
        let options = PhoneLookupOptions(allowsNetwork: true, recordsHistory: true, allowsLocalModel: true)
        let services = liveLike(calls).restricted(to: options, engines: [.local], runtime: .actionExtension)
        #expect(services.engines().isEmpty)
        #expect(services.explanationUnavailable()?.localizedDescription == PhoneLookupServiceError.localUnavailableInExtension.localizedDescription)
        let model = LookupModel()
        defer { model.cancel() }
        model.services = services
        model.lookup("auditrecordpayload")
        #expect(await eventually { !model.translating && model.translationError != nil })
        #expect(model.translationError == PhoneLookupServiceError.localUnavailableInExtension.localizedDescription)
        #expect(calls.remote == 0 && calls.local == 0)

        let context = try #require(SentenceContext.locating("auditrecordpayload", in: "The auditrecordpayload is synthetic."))
        model.lookup("auditrecordpayload", context: context)
        #expect(await eventually { if case .failed = model.contextState { return true }; return false })
        if case let .failed(message) = model.contextState {
            #expect(message == PhoneLookupServiceError.localUnavailableInExtension.localizedDescription)
        }
        #expect(calls.gather == 0 && calls.remote == 0 && calls.local == 0)
    }

    @Test func noNetworkExtensionCannotEnableTheLocalModel() {
        let calls = Calls()
        let services = liveLike(calls).restricted(to: .localOnly, engines: [.openAI, .local], runtime: .actionExtension)
        #expect(services.engines().isEmpty)
        #expect(services.explanationUnavailable() != nil)
        #expect(!services.transports.isAvailable(.local))
        #expect(calls.local == 0 && calls.remote == 0)
    }

    /// Establishes lookedUp synchronously, then stops asynchronous work before supplying synthetic results.
    private func stoppedModel(_ query: String = "auditrecordpayload") -> LookupModel {
        let model = LookupModel()
        model.services = LookupServices(dictionary: { _ in .notFound(suggestions: []) },
                                        transports: .fake(), gather: { _, _ in ([], nil, [], nil, []) },
                                        autoPlay: { false }, hasDictionaryKey: { true })
        model.lookup(query)
        model.cancel()
        model.reference = nil
        model.prons = []
        model.definitionSources = []
        model.translation = ""
        model.translationError = nil
        return model
    }

    @Test func historyRecordIsPure() throws {
        let model = stoppedModel()
        defer { model.cancel() }
        let temp = TemporaryDirectory()
        let store = HistoryStore(url: temp.url.appendingPathComponent("history.sqlite"))
        model.history = store
        model.translation = "synthetic explanation"
        let first = try #require(model.historyRecord())
        let second = try #require(model.historyRecord())
        #expect(first.query == second.query && first.snapshot.explanation == second.snapshot.explanation)
        #expect(store.entries.isEmpty && model.historyID == nil)
        #expect(model.translation == "synthetic explanation")
    }

    @Test func emptyAndSentenceResultsProduceNoHistoryRecord() {
        let empty = LookupModel()
        #expect(empty.historyRecord() == nil)
        let word = stoppedModel()
        defer { word.cancel() }
        #expect(word.historyRecord() == nil)
        let sentence = stoppedModel("This is a complete synthetic sentence.")
        defer { sentence.cancel() }
        sentence.translation = "synthetic translation"
        #expect(sentence.historyRecord(includingPartialExplanation: true) == nil)
    }

    @Test func localGlossProducesHistoryRecordAndRemainsVisibleOnFailure() throws {
        let model = stoppedModel()
        defer { model.cancel() }
        model.reference = ECDictEntry(word: "auditrecordpayload", translations: ["synthetic local gloss"], tags: [],
                                     collinsStars: 0, oxford3000: false, lemma: nil)
        model.translationError = "synthetic failure"
        let record = try #require(model.historyRecord())
        #expect(record.snapshot.explanation == "synthetic local gloss")
        #expect(record.snapshot.explanationTitle == "本地词典" && model.showsLocalReference)
        model.translationError = nil
        model.translation = "complete answer"
        #expect(!model.showsLocalReference)
        #expect(model.historyRecord()?.snapshot.explanation == "complete answer")
    }

    @Test func partialExplanationKeepsInterruptedMarkerWithoutMutatingText() throws {
        let model = stoppedModel()
        defer { model.cancel() }
        model.translating = true
        model.translation = "partial synthetic answer"
        model.engine = "test engine"
        #expect(model.historyRecord() == nil)
        let record = try #require(model.historyRecord(includingPartialExplanation: true))
        #expect(record.snapshot.explanation == "partial synthetic answer\n\n（未完：生成被中断）")
        #expect(record.snapshot.engine == "test engine")
        #expect(model.translation == "partial synthetic answer" && model.historyID == nil)
    }

    @Test func cancelledDeferredLookupDoesNotCommitHistory() throws {
        let temp = TemporaryDirectory()
        let store = HistoryStore(url: temp.url.appendingPathComponent("history.sqlite"))
        let model = stoppedModel()
        model.translation = "eligible but uncommitted synthetic answer"
        #expect(model.historyRecord() != nil)
        #expect(model.history == nil)
        model.cancel()
        #expect(store.entries.isEmpty && model.historyID == nil)
    }

    @Test func defaultIncrementalHistoryStillCountsOncePerLookup() async throws {
        let temp = TemporaryDirectory()
        let store = HistoryStore(url: temp.url.appendingPathComponent("history.sqlite"))
        let model = LookupModel()
        defer { model.cancel() }
        model.history = store
        model.services = LookupServices(
            dictionary: { word in
                .found(MWEntry(headword: word, prons: [],
                               definitions: [DefinitionGroup(partOfSpeech: "n.", definitions: ["a synthetic payload"])],
                               definitionSource: "synthetic dictionary"))
            },
            transports: .fake(stream: { _ in chunks(["synthetic complete answer"]) }),
            gather: { _, _ in ([], nil, [], nil, []) }, engines: { [.claudeCode] }, autoPlay: { false },
            hasDictionaryKey: { true })
        model.lookup("auditrecordpayload")
        #expect(await eventually { !model.translating && model.mwState == .found })
        #expect(store.entries.count == 1 && store.entries.first?.count == 1)
        #expect(store.entries.first?.explanation == "synthetic complete answer")
        #expect(model.historyID == store.entries.first?.id)
        model.lookup("auditrecordpayload")
        #expect(await eventually { !model.translating && model.mwState == .found })
        #expect(store.entries.count == 1 && store.entries.first?.count == 2)
        model.saveWhatIsShown()
        #expect(store.entries.first?.count == 2)
    }

    @Test func unansweredContextDoesNotOverwriteAnExistingAnswer() throws {
        let model = stoppedModel()
        defer { model.cancel() }
        let context = try #require(SentenceContext.locating("auditrecordpayload", in: "The auditrecordpayload is synthetic."))
        model.sentenceContext = context
        model.contextState = .loading
        model.translation = "synthetic valid entry"
        let record = try #require(model.historyRecord())
        var existing = HistoryEntry(date: Date(), query: record.query)
        existing.context = HistoryEntry.Context(sentence: context.sentence, location: context.target.location,
                                               length: context.target.length, meaningZh: "existing complete answer")
        existing.merge(record.snapshot)
        #expect(existing.context?.meaningZh == "existing complete answer")
    }
}
