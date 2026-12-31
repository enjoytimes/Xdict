import Foundation
import Testing
@testable import Dict

@MainActor struct AudioReviewTests {
    private let url = URL(string: "https://example.invalid/recording.mp3")!

    private func stalledLookup(autoPlay: Bool, spoken: Recorder) -> (LookupModel, Deadline.OneShot<MWResult>) {
        let gate = Deadline.OneShot<MWResult>()
        let model = LookupModel()
        model.services = LookupServices(dictionary: { _ in
            // Deliberately ignores cancellation, as a hung shared network request may do.
            try await withCheckedThrowingContinuation { gate.attach($0) }
        }, transports: .fake(stream: { _ in chunks(["解释"]) }), gather: { _, _ in ([], nil, [], nil, []) },
            autoPlay: { autoPlay }, playWord: { _ in }, speakWord: { spoken.add($0) }, wordLookupTimeout: 0.02,
            isOffline: { true })
        return (model, gate)
    }

    @Test func stalledWordLookupSynthesizesOnceAndDropsItsLateAnswer() async throws {
        let spoken = Recorder()
        let (model, gate) = stalledLookup(autoPlay: true, spoken: spoken)
        defer { gate.resume(.success(.notFound(suggestions: []))); model.cancel() }
        model.lookup("printed", context: SentenceContext.locating("printed", in: "They printed the book.")!)
        let deadline = Date().addingTimeInterval(2)
        while spoken.all.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        #expect(spoken.all == ["printed"])
        #expect(model.synthesizedWord == "printed")
        #expect(model.mwState == .failed(MWError.readable(MWError.timeout)))
        gate.resume(.success(.notFound(suggestions: ["print"])))
        try await Task.sleep(nanoseconds: 30_000_000)
        #expect(spoken.all == ["printed"])
        #expect(model.mwState == .failed(MWError.readable(MWError.timeout)))
    }

    @Test func slowOnlineLookupIsNotShortened() async throws {
        let spoken = Recorder()
        let (model, gate) = stalledLookup(autoPlay: true, spoken: spoken)
        model.services.isOffline = { false }
        defer { gate.resume(.success(.notFound(suggestions: []))); model.cancel() }
        model.lookup("read")
        try await Task.sleep(nanoseconds: 80_000_000)
        #expect(model.mwState == .loading)
        #expect(spoken.all.isEmpty)
        model.cancel()
    }

    @Test func stalledWordLookupHonorsAutoplayOff() async throws {
        let spoken = Recorder()
        let (model, gate) = stalledLookup(autoPlay: false, spoken: spoken)
        defer { gate.resume(.success(.notFound(suggestions: []))); model.cancel() }
        model.lookup("printed")
        let deadline = Date().addingTimeInterval(2)
        while model.mwState == .loading, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        #expect(model.synthesizedWord == "printed")
        #expect(spoken.all.isEmpty)
        model.speakSynthesized("printed")
        #expect(spoken.all == ["printed"])
    }

    @Test(arguments: [false, true]) func stalledLookupCannotSpeakAfterCancellationOrReplacement(replace: Bool) async throws {
        let spoken = Recorder()
        let (model, gate) = stalledLookup(autoPlay: true, spoken: spoken)
        defer { gate.resume(.success(.notFound(suggestions: []))); model.cancel() }
        model.lookup("printed")
        if replace { model.lookup("") } else { model.cancel() }
        try await Task.sleep(nanoseconds: 60_000_000)
        gate.resume(.success(.notFound(suggestions: [])))
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(spoken.all.isEmpty)
        if replace { #expect(model.mwState == .idle) }
    }

    @Test func configuredVoiceOrderStopsAtSystemAndOfflineOnlyRemovesEdge() {
        let edge = SentenceSpeaker.Reader.live(.init(name: "edge", deadline: 5, speak: { _, _, _ in }, cancel: {}))
        let kokoro = SentenceSpeaker.Reader.live(.init(name: "kokoro", deadline: 5, speak: { _, _, _ in }, cancel: {}))
        let cases: [([SentenceSpeaker.Provider], [String], [String])] = [
            ([.edge, .kokoro, .system], ["edge", "kokoro"], ["kokoro"]),
            ([.kokoro, .edge, .system], ["kokoro", "edge"], ["kokoro"]),
            ([.kokoro, .system, .edge], ["kokoro"], ["kokoro"]),
            ([.edge, .system, .kokoro], ["edge"], []),
            ([.system, .edge, .kokoro], [], []),
            ([.system, .kokoro, .edge], [], []),
        ]
        for (order, online, offline) in cases {
            #expect(SentenceSpeaker.readers(order: order, edge: edge, kokoro: kokoro).map(\.name) == online)
            #expect(SentenceSpeaker.readers(order: order.filter { $0 != .edge }, edge: nil, kokoro: kokoro).map(\.name) == offline)
        }
    }

    @Test func offlineWordAndSentenceSkipCloudReaders() async throws {
        let speaker = SentenceSpeaker()
        speaker.volume = 0
        speaker.stopsOtherAudio = {}
        speaker.isOffline = { true }
        var firstEvents: (@MainActor (SentenceSpeaker.LiveEvent) -> Void)?
        var cancelled = 0
        var fallback: [String] = []
        let slow = SentenceSpeaker.Reader.live(.init(name: "slow", deadline: 5, speak: { _, _, event in
            firstEvents = event
        }, cancel: { cancelled += 1 }))
        let local = SentenceSpeaker.Reader.live(.init(name: "local", deadline: 5, speak: { text, _, event in
            fallback.append(text)
            event(.started)
        }, cancel: {}))
        speaker.wordReaders = { [slow, local] }
        speaker.offlineWordReaders = { [local] }
        speaker.offlineReaders = { [local] }
        speaker.readers = { [slow, local] }
        defer { speaker.stop() }
        speaker.speakWord("printed")
        let deadline = Date().addingTimeInterval(2)
        while fallback.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        #expect(fallback == ["printed"])
        #expect(cancelled == 0)
        #expect(firstEvents == nil)
        #expect(speaker.source == "local")
        firstEvents?(.started)
        firstEvents?(.ended)
        #expect(speaker.source == "local")
        speaker.speak("They printed it.")
        let sentenceDeadline = Date().addingTimeInterval(2)
        while fallback.count < 2, Date() < sentenceDeadline { try await Task.sleep(nanoseconds: 1_000_000) }
        #expect(fallback == ["printed", "They printed it."])
        #expect(!speaker.loading)
        #expect(firstEvents == nil)
        #expect(speaker.source == "local")
    }

    @Test(arguments: [false, true], [false, true])
    func onlineOrUnknownWordAndSentenceKeepConfiguredOrder(unknown: Bool, word: Bool) async throws {
        let speaker = SentenceSpeaker()
        speaker.stopsOtherAudio = {}
        speaker.isOffline = {
            if unknown { throw SentenceSpeaker.Failure.failed("unknown path") }
            return false
        }
        var calls: [String] = []
        let configured = SentenceSpeaker.Reader.live(.init(name: "configured", deadline: 5, speak: { text, _, event in
            calls.append(text)
            event(.started)
        }, cancel: {}))
        let edge = SentenceSpeaker.Reader.live(.init(name: "edge", deadline: 5, speak: { _, _, _ in
            Issue.record("Edge bypassed the configured first reader")
        }, cancel: {}))
        speaker.readers = { [configured, edge] }
        speaker.wordReaders = { [configured, edge] }
        speaker.offlineReaders = { Issue.record("Online/unknown path selected offline readers"); return [] }
        speaker.offlineWordReaders = { Issue.record("Online/unknown path selected offline word readers"); return [] }
        defer { speaker.stop() }
        if word { speaker.speakWord("Read this sentence.") } else { speaker.speak("Read this sentence.") }
        let deadline = Date().addingTimeInterval(2)
        while calls.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        #expect(calls == ["Read this sentence."])
        #expect(speaker.source == "configured")
    }

    @Test(arguments: [false, true]) func stoppedOrSameTextReplacementDropsLateRoute(replace: Bool) async throws {
        let speaker = SentenceSpeaker()
        speaker.stopsOtherAudio = {}
        var pending: [CheckedContinuation<Bool, Error>] = []
        speaker.isOffline = { try await withCheckedThrowingContinuation { pending.append($0) } }
        var calls: [Double] = []
        let local = SentenceSpeaker.Reader.live(.init(name: "local", deadline: 5, speak: { _, rate, event in
            calls.append(rate)
            event(.started)
        }, cancel: {}))
        speaker.readers = { [local] }
        speaker.offlineReaders = { [local] }
        defer { speaker.stop() }
        speaker.speak("Same sentence.")
        let deadline = Date().addingTimeInterval(2)
        while pending.count < 1, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        #expect(pending.count == 1)
        if replace {
            speaker.speak("Same sentence.")
            while pending.count < 2, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
            #expect(pending.count == 2)
            if pending.count == 2 { pending[1].resume(returning: true) }
            try await Task.sleep(nanoseconds: 20_000_000)
        } else {
            speaker.stop()
        }
        pending.first?.resume(returning: false)
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(calls.count == (replace ? 1 : 0))
        #expect(speaker.loading == false)
        #expect(speaker.speaking == (replace ? "Same sentence." : nil))
    }

    @Test func naturalFinishBeforeQueuedStartNeverFallsBack() {
        var event: ((WordAudio.RecordingEvent) -> Void)?
        var spoken: [String] = []
        var cancelled = 0
        let audio = WordAudio(startRecording: { _, callback in
            event = callback
            return { cancelled += 1 }
        })
        audio.stopsSentence = {}
        audio.play(url, word: "read", speakWord: { spoken.append($0) })
        event?(.finished)
        event?(.started)
        event?(.failed)
        #expect(spoken.isEmpty)
        #expect(cancelled == 1)
        #expect(!audio.isPlaying)
    }

    @Test func manualFailureSaysTheRecordedBaseNotTheInflectedQuery() {
        var entry = HistoryEntry(date: Date(), query: "contracts")
        entry.headword = "contract"
        var event: ((WordAudio.RecordingEvent) -> Void)?
        var spoken: [String] = []
        let audio = WordAudio(startRecording: { _, callback in event = callback; return {} })
        audio.stopsSentence = {}
        var pron = HistoryEntry.Pron(partOfSpeech: "verb", transcription: "", audioURL: url)
        pron.headword = "contract"
        // A mixed entry's title need not be the word on this particular recording row.
        entry.headword = "other entry"
        audio.play(url, word: pron.headword ?? entry.title, speakWord: { spoken.append($0) })
        event?(.failed)
        event?(.failed)
        #expect(spoken == ["contract"])
        #expect(!audio.isPlaying)
        // Older records without a row headword still have a usable entry-level fallback.
        pron.headword = nil
        entry.headword = "contract"
        #expect((pron.headword ?? entry.title) == "contract")
        entry.headword = ""
        #expect((pron.headword ?? entry.title) == "contracts")
    }

    @Test func historyPronunciationDecodesBeforeAndAfterHeadwordWasStored() throws {
        let old = Data(#"{"partOfSpeech":"verb","transcription":"read","audioURL":"https://example.invalid/recording.mp3"}"#.utf8)
        let previous = try JSONDecoder().decode(HistoryEntry.Pron.self, from: old)
        #expect(previous.headword == nil)
        var current = previous
        current.headword = "read"
        #expect(try JSONDecoder().decode(HistoryEntry.Pron.self, from: JSONEncoder().encode(current)) == current)
    }

    @Test func manualFallbackIsInvalidatedByReplacementAndStop() {
        var events: [((WordAudio.RecordingEvent) -> Void)] = []
        var spoken: [String] = []
        let audio = WordAudio(startRecording: { _, callback in events.append(callback); return {} })
        audio.stopsSentence = {}
        audio.play(url, word: "first", speakWord: { spoken.append($0) })
        audio.play(url, word: "second", speakWord: { spoken.append($0) })
        events[0](.failed)
        events[0](.finished)
        #expect(audio.isPlaying)
        #expect(spoken.isEmpty)
        audio.stop()
        events[1](.failed)
        #expect(spoken.isEmpty)
        audio.play(url, word: "third", speakWord: { spoken.append($0) })
        events[2](.failed)
        #expect(spoken == ["third"])
    }

    @Test func synchronousManualFailureDoesNotCancelItsReplacement() {
        var attempts = 0
        var cancelled = 0
        let audio = WordAudio(startRecording: { _, event in
            attempts += 1
            if attempts == 1 { event(.failed) }
            return { cancelled += 1 }
        })
        audio.stopsSentence = {}
        audio.play(url, word: "contract", speakWord: { _ in audio.play(url) })
        #expect(attempts == 2)
        #expect(cancelled == 1)
        #expect(audio.isPlaying)
        audio.stop()
        #expect(cancelled == 2)
    }

    @Test func manualTimeoutFallsBackButFinishedOrStartedRecordingsDoNot() async throws {
        var events: [((WordAudio.RecordingEvent) -> Void)] = []
        var spoken: [String] = []
        let audio = WordAudio(startupTimeout: 1_000_000, startRecording: { _, callback in events.append(callback); return {} })
        audio.stopsSentence = {}
        defer { audio.stop() }
        audio.play(url, word: "timeout", speakWord: { spoken.append($0) })
        let deadline = Date().addingTimeInterval(2)
        while spoken.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        #expect(spoken == ["timeout"])
        audio.play(url, word: "finished", speakWord: { spoken.append($0) })
        events[1](.finished)
        audio.play(url, word: "started", speakWord: { spoken.append($0) })
        events[2](.started)
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(audio.isPlaying)
        #expect(spoken == ["timeout"])
        events[2](.failed)
        #expect(spoken == ["timeout"])
    }

    @Test func manualPlaybackDuringPendingContextIsNotInterruptedByLateAutoPlay() async throws {
        let nounURL = URL(string: "https://media.merriam-webster.com/audio/prons/en/us/mp3/r/record01.mp3")!
        let verbURL = URL(string: "https://media.merriam-webster.com/audio/prons/en/us/mp3/r/record02.mp3")!
        let entry = MWEntry(
            headword: "record",
            prons: [
                Pronunciation(headword: "record", partOfSpeech: "noun", transcription: "ˈre-kərd", audioURL: nounURL),
                Pronunciation(headword: "record", partOfSpeech: "verb", transcription: "ri-ˈkȯrd", audioURL: verbURL),
            ],
            definitions: [
                DefinitionGroup(partOfSpeech: "noun", definitions: ["an official written account"]),
                DefinitionGroup(partOfSpeech: "verb", definitions: ["to set down in writing"]),
            ]
        )
        let senses = [
            Sense(id: "1", source: "MW", headword: "record", partOfSpeech: "noun", text: "an official written account", example: nil, labels: [], isPhrase: false),
            Sense(id: "2", source: "MW", headword: "record", partOfSpeech: "verb", text: "to set down in writing", example: nil, labels: [], isPhrase: false),
        ]
        let sentence = "Please record the meeting carefully."
        let context = try #require(SentenceContext.locating("record", in: sentence))

        let matchedReply: [String: Any] = ["status": "matched", "chosen": 2, "meaning_zh": "记录", "sentence_zh": "请仔细记录会议。"]

        // 1. User clicks sentence speaker while context sense is still loading -> late sense result must not auto-play over it.
        do {
            let senseGate = Gate()
            var played: [URL] = []
            var spoken: [String] = []
            let transports = ModelTransports.fake(structured: { _, _ in
                await senseGate.wait()
                return matchedReply
            })
            let model = LookupModel()
            model.services = LookupServices(
                dictionary: { _ in .found(entry) },
                transports: transports,
                gather: { _, _ in (senses, nil, [], nil, ["record"]) },
                autoPlay: { true },
                playWord: { played.append($0) },
                speakWord: { spoken.append($0) }
            )
            defer { model.cancel() }
            model.lookup("record", context: context)
            #expect(await eventually { model.mwState == .found && model.contextState == .loading })
            #expect(played.isEmpty)

            model.userStartedAudio()
            await senseGate.open()
            #expect(await eventually { if case .result = model.contextState { return true }; return false })
            #expect(played.isEmpty)
            #expect(spoken.isEmpty)
        }

        // 2. User clicks MW speaker while context sense is still loading -> plays immediately, sense lookup finishes cleanly, no second auto-play.
        do {
            let senseGate = Gate()
            var played: [URL] = []
            let transports = ModelTransports.fake(structured: { _, _ in
                await senseGate.wait()
                return matchedReply
            })
            let model = LookupModel()
            model.services = LookupServices(
                dictionary: { _ in .found(entry) },
                transports: transports,
                gather: { _, _ in (senses, nil, [], nil, ["record"]) },
                autoPlay: { true },
                playWord: { played.append($0) },
                speakWord: { _ in }
            )
            defer { model.cancel() }
            model.lookup("record", context: context)
            #expect(await eventually { model.mwState == .found && model.contextState == .loading })

            model.play(nounURL, word: "record")
            #expect(played == [nounURL])
            #expect(model.contextState == .loading)

            await senseGate.open()
            #expect(await eventually { if case .result = model.contextState { return true }; return false })
            #expect(played == [nounURL])
        }

        // 3. Even without userStartedAudio(), active audio blocks late auto-play from cutting it off.
        do {
            let senseGate = Gate()
            var played: [URL] = []
            let transports = ModelTransports.fake(structured: { _, _ in
                await senseGate.wait()
                return matchedReply
            })
            let model = LookupModel()
            model.services = LookupServices(
                dictionary: { _ in .found(entry) },
                transports: transports,
                gather: { _, _ in (senses, nil, [], nil, ["record"]) },
                autoPlay: { true },
                playWord: { played.append($0) },
                speakWord: { _ in },
                isAudioActive: { true }
            )
            defer { model.cancel() }
            model.lookup("record", context: context)
            #expect(await eventually { model.mwState == .found && model.contextState == .loading })
            await senseGate.open()
            #expect(await eventually { if case .result = model.contextState { return true }; return false })
            #expect(played.isEmpty)
        }

        // 4. Choosing a sense in `choose(_:)` still replaces an active synthesized guess with the settled recording.
        do {
            var played: [URL] = []
            var spoken: [String] = []
            let transports = ModelTransports.fake(structured: { schema, _ in
                if (schema["properties"] as? [String: Any])?["chosen"] == nil { return ["meaning_zh": "记录"] }
                return ["status": "no_fit", "chosen": 0, "meaning_zh": "记录", "sentence_zh": "请仔细记录会议。"]
            })
            let model = LookupModel()
            model.services = LookupServices(
                dictionary: { _ in .found(entry) },
                transports: transports,
                gather: { _, _ in (senses, nil, [], nil, ["record"]) },
                autoPlay: { true },
                playWord: { played.append($0) },
                speakWord: { spoken.append($0) },
                isAudioActive: { false }
            )
            defer { model.cancel() }
            model.lookup("record", context: context)
            #expect(await eventually { spoken == ["record"] })
            // Synthesized audio is still playing when the reader picks the verb sense: replacement must still play.
            model.services.isAudioActive = { true }
            model.choose(senses[1])
            #expect(played == [verbURL])
        }
    }
}
