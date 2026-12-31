import AVFoundation
import Foundation
import SwiftUI

/// Reads a sentence aloud, in the first of its voices (`readers`) that can: on the Mac Jenny in Edge (EdgeSpeech),
/// then Kokoro's Bella (KokoroSpeech). A voice that fails or
/// doesn't start within its deadline hands the sentence to the next one on the same tap, and the best English system
/// voice reads when none can, so the button always reads. Audio a voice hands over is kept (SpeechCache), so a
/// sentence read again starts at once. A downloaded Enhanced or Premium system voice (System Settings →
/// Accessibility → Read & Speak) is picked up without a setting.
@MainActor
final class SentenceSpeaker: NSObject, ObservableObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    static let shared: SentenceSpeaker = {
        let speaker = SentenceSpeaker()
        speaker.isOffline = { try await Connectivity.isOffline() }
        return speaker
    }()

    /// A voice that hands over the sentence's audio, which is played here and kept: its name (for reports), the voice
    /// it reads in (for the cache), how long it may take, and how to get the audio.
    struct Remote {
        let name: String
        let voice: String
        var deadline: TimeInterval = 4
        /// The sentence and the speed (1 = the voice's usual pace for reading along).
        let synthesize: @Sendable (String, Double) async throws -> Data
    }

    /// Why a voice didn't read.
    enum Failure: Error, Equatable {
        case failed(String)
    }

    /// What a voice that plays the sentence itself says as it goes.
    enum LiveEvent: Equatable {
        case started, ended
        case failed(String)
    }

    /// A voice that plays the sentence itself (Edge): it only says when it starts and ends. Once it has started
    /// nothing else reads that sentence, even if it stops half way: two voices must never read at once.
    struct Live {
        let name: String
        /// How long it may take to start before the next voice reads instead (it is then stopped).
        let deadline: TimeInterval
        /// Reads the sentence at the speed; what happens is told, on the main actor, to the closure.
        let speak: @MainActor (String, Double, @escaping @MainActor (LiveEvent) -> Void) -> Void
        let cancel: @MainActor () -> Void
    }

    /// A voice the reader may choose for Edge or Kokoro in 设置 › 朗读: how that helper names it, the name it goes by,
    /// and what it sounds like.
    struct Choice: Identifiable, Equatable {
        let id: String
        let name: String
        let sound: String

        /// What 设置 › 朗读 reads in it when it is chosen.
        var sample: String { "Hi, I'm \(name). This is how I will read your sentences." }

        /// The stored choice when it is still offered; otherwise `fallback`.
        static func chosen(_ stored: String?, among choices: [Choice], fallback: String) -> String {
            stored.flatMap { id in choices.first { $0.id == id }?.id } ?? fallback
        }
    }

    enum Reader {
        case remote(Remote)
        case live(Live)

        var name: String {
            switch self {
            case let .remote(remote): remote.name
            case let .live(live): live.name
            }
        }
    }

    /// What is being said is a word without a recording, read in `wordReaders`.
    private var sayingWord = false
    /// The text being read, so its speaker button can turn into a stop button.
    @Published private(set) var speaking: String?
    /// Waiting for a voice's audio, or for it to start.
    @Published private(set) var loading = false
    /// Who is reading the current sentence: the voice's name, or the system voice's identifier.
    private(set) var source: String?
    /// The voices to try, in order, before the system voice; asked at each tap (a key or switch changed in Settings
    /// takes effect at once). Tests set it.
    var readers: () -> [Reader] = { SentenceSpeaker.configuredReaders() }
    /// Words without a recording respect the same configured voice order as sentences.
    var wordReaders: () -> [Reader] = { SentenceSpeaker.configuredReaders() }
    var isOffline: () async throws -> Bool = { false }
    /// Offline sentences keep the chosen order, omitting Edge's online voice.
    var offlineReaders: () -> [Reader] = { SentenceSpeaker.configuredOfflineReaders() }
    /// Never try Edge's online voice when the path is explicitly offline.
    var offlineWordReaders: () -> [Reader] = { SentenceSpeaker.configuredOfflineReaders() }

    private static func configuredOfflineReaders() -> [Reader] {
        #if os(macOS)
        let kokoro = KokoroSpeech.shared.isInstalled ? Reader.remote(KokoroSpeech.shared.remote) : nil
        return SentenceSpeaker.readers(order: SentenceSpeaker.order(in: AppDefaults.store).filter { $0 != .edge },
                                       edge: nil, kokoro: kokoro)
        #else
        return []
        #endif
    }
    var cache = SpeechCache.shared
    /// Where the speed is kept: the app's settings; tests give a speaker its own.
    var defaults: UserDefaults = AppDefaults.store
    static let rateKey = "speechRate"
    /// The speeds offered beside the speaker, 1 being each voice's usual pace for reading along.
    static let rates: [Double] = [0.6, 0.75, 0.9, 1, 1.25]

    /// The chosen speed, kept for the next sentence. Changed while a sentence is read, it reads that one again.
    var rate: Double {
        get {
            let stored = defaults.double(forKey: Self.rateKey)
            return Self.rates.contains(stored) ? stored : 1
        }
        set {
            guard newValue != rate else { return }
            objectWillChange.send()
            defaults.set(newValue, forKey: Self.rateKey)
            if let speaking { sayingWord ? speakWord(speaking) : speak(speaking) }
        }
    }

    nonisolated static func label(_ rate: Double) -> String {
        String(format: "%g×", rate)
    }

    /// 0 in tests, so they run the voices without being heard.
    var volume: Float = 1
    private let synthesizer = AVSpeechSynthesizer()
    private var player: AVAudioPlayer?
    private var fetch: Task<Void, Never>?
    /// A stop, replacement, or speed change invalidates even a same-text request.
    private var request: UUID?
    private var watch: Task<Void, Never>?
    /// Stops the voice that plays the sentence itself, while it is starting or reading.
    private var stopLive: (() -> Void)?
    /// What is being read (an utterance, a player, or a live voice's run), held here: the end of one stopped for
    /// another must not turn the new one's button off. Compared as objects, never by address: a freed one's address
    /// can be the next one's.
    private(set) var current: AnyObject?
    /// Stops a word's pronunciation as a sentence starts, so the two are never heard together; tests replace it.
    var stopsOtherAudio: () -> Void = { WordAudio.shared.stop() }
    /// After a refusal or repeated failures a voice is left alone for a while, so a tap doesn't wait for the same
    /// failure each time.
    private var failures: [String: Int] = [:]
    private var resting: [String: Date] = [:]
    /// Identifies one live voice's reading of one sentence.
    private final class LiveRun {}

    /// The app uses `shared`; tests make their own, which nothing else stops.
    override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// Reads `text`, or stops it if it is the one being read (or loading).
    func toggle(_ text: String) {
        if speaking == text { stop() } else { speak(text) }
    }

    func speak(_ text: String) {
        route(text, word: false)
    }

    /// Says a word that has no recording of its own (printed, kept), or stops it if it is the one being said.
    func toggleWord(_ word: String) {
        if speaking == word { stop() } else { speakWord(word) }
    }

    func speakWord(_ word: String) {
        route(word, word: true)
    }

    private func route(_ text: String, word: Bool) {
        stop()
        guard !Self.spoken(text).isEmpty else { return }
        let token = UUID()
        request = token
        stopsOtherAudio()
        speaking = text
        loading = true
        sayingWord = word
        // Kept audio sends nothing to a provider. Preserve instant replay when the first configured voice has it;
        // a failed decode still goes through route selection before any synthesis is attempted.
        let configured = (word ? wordReaders() : readers())
            .filter { resting[$0.name].map { $0 < Date() } ?? true }
        if case let .remote(first)? = configured.first,
           let audio = cache.audio(for: SpeechCache.key(for: Self.spoken(text), voice: Self.cached(first.voice, at: rate))),
           play(audio, from: first.name) {
            loading = false
            return
        }
        fetch = Task { [weak self] in
            guard let self else { return }
            let offline: Bool
            do {
                offline = try await self.isOffline()
            } catch {
                guard !Task.isCancelled, self.request == token else { return }
                if error is CancellationError { self.stop(); return }
                // An unavailable observation is unknown, not evidence that the route is offline.
                offline = false
            }
            guard !Task.isCancelled, self.request == token else { return }
            let available = word
                ? (offline ? self.offlineWordReaders() : self.wordReaders())
                : (offline ? self.offlineReaders() : self.readers())
            let readers = available.filter { self.resting[$0.name].map { $0 < Date() } ?? true }
            // `read` stops the current fetch. Detach it only after checking its identity.
            self.fetch = nil
            self.read(text, with: readers, otherwise: nil)
            self.sayingWord = word
        }
    }

    /// Reads `text` in `reader` alone, as 设置 › 朗读 lets a voice be heard while choosing it: even when it is resting,
    /// and if it can't read, no other voice does (that would pass for it) and `failed` is told.
    func preview(_ text: String, with reader: Reader, failed: @escaping () -> Void) {
        sayingWord = false
        read(text, with: [reader], otherwise: failed)
    }

    /// Reads `text` in the first of `readers` that can, then in the system voice, unless `failed` is given: then
    /// nothing more reads, and it is told.
    private func read(_ text: String, with readers: [Reader], otherwise failed: (() -> Void)?) {
        stop()
        let line = Self.spoken(text)
        guard !line.isEmpty else { return }
        let token = UUID()
        request = token
        stopsOtherAudio()
        speaking = text
        let rate = rate
        // The first voice's kept audio plays at once, without a wait.
        if case let .remote(first)? = readers.first,
           let audio = cache.audio(for: SpeechCache.key(for: line, voice: Self.cached(first.voice, at: rate))),
           play(audio, from: first.name) {
            return
        }
        guard !readers.isEmpty else {
            speakWithSystem(line, rate: rate)
            return
        }
        loading = true
        fetch = Task { [weak self] in
            for reader in readers {
                guard let self, !Task.isCancelled, self.request == token else { return }
                let reads: Bool
                switch reader {
                case let .remote(remote): reads = await self.read(line, at: rate, with: remote)
                case let .live(live): reads = await self.read(line, at: rate, with: live)
                }
                if reads { return }
            }
            guard let self, !Task.isCancelled, self.request == token else { return }
            self.loading = false
            if let failed {
                self.stop()
                failed()
                return
            }
            self.speakWithSystem(line, rate: rate)
        }
    }

    /// Plays `remote`'s audio for the line (kept, or fetched within its deadline); false if it can't.
    private func read(_ line: String, at rate: Double, with remote: Remote) async -> Bool {
        let key = SpeechCache.key(for: line, voice: Self.cached(remote.voice, at: rate))
        if let audio = cache.audio(for: key), play(audio, from: remote.name) {
            loading = false
            return true
        }
        let result = await Self.within(remote.deadline) { try await remote.synthesize(line, rate) }
        guard !Task.isCancelled else { return false }
        switch result {
        case let .success(audio):
            // Audio that won't play is the voice failing too: otherwise one that keeps sending it is never rested.
            guard play(audio, from: remote.name) else {
                failed(remote.name, Failure.failed("unplayable audio"))
                return false
            }
            failures[remote.name] = 0
            loading = false
            cache.store(audio, for: key)
            return true
        case let .failure(error):
            failed(remote.name, error)
            return false
        }
    }

    /// Has `live` read the line; false if it fails or doesn't start within its deadline (it is then stopped). Once
    /// it has started it is the one reading, whatever happens next.
    private func read(_ line: String, at rate: Double, with live: Live) async -> Bool {
        // This reading of the line: what the voice says afterwards about an earlier one is told apart by it.
        let run = LiveRun()
        var waiting: CheckedContinuation<Bool, Never>?
        var started = false
        var deadlineTask: Task<Void, Never>?
        func answer(_ reads: Bool) {
            deadlineTask?.cancel()
            deadlineTask = nil
            waiting?.resume(returning: reads)
            waiting = nil
        }
        return await withCheckedContinuation { continuation in
            waiting = continuation
            stopLive = { live.cancel(); answer(false) }
            live.speak(line, rate) { [weak self] event in
                guard let self else { return }
                switch event {
                case .started:
                    // Only while it is still waited for: after its deadline, or once stopped, another voice (or
                    // none) has the sentence.
                    guard waiting != nil, !started else { return }
                    started = true
                    self.failures[live.name] = 0
                    self.current = run
                    self.source = live.name
                    self.loading = false
                    answer(true)
                case let .failed(reason):
                    if started {
                        self.finished(run)
                    } else if waiting != nil {
                        self.failed(live.name, Failure.failed(reason))
                        self.stopLive = nil
                        answer(false)
                    }
                case .ended:
                    if started {
                        self.finished(run)
                    } else if waiting != nil {
                        self.stopLive = nil
                        answer(false)
                    }
                }
            }
            deadlineTask = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: UInt64(max(0, live.deadline) * 1_000_000_000)) } catch { return }
                guard waiting != nil, !started else { return }
                live.cancel()
                self?.stopLive = nil
                self?.failed(live.name, Failure.failed("did not start"))
                answer(false)
            }
        }
    }

    /// Silences whatever is sounding, even what the button no longer shows (a voice that started after it was given
    /// up on), then turns the button off.
    func stop() {
        request = nil
        fetch?.cancel()
        fetch = nil
        watch?.cancel()
        let stopLive = stopLive
        self.stopLive = nil
        stopLive?()
        player?.stop()
        player = nil
        synthesizer.stopSpeaking(at: .immediate)
        guard speaking != nil else { return }
        current = nil
        speaking = nil
        loading = false
        source = nil
        deactivateAudio()
    }

    /// Whether the system voice or played audio is sounding.
    var isSounding: Bool { synthesizer.isSpeaking || player?.isPlaying == true }

    func resetFailures() {
        failures = [:]
        resting = [:]
    }

    /// Two failures in a row rest the voice for ten minutes.
    private func failed(_ name: String, _ error: Error) {
        let count = (failures[name] ?? 0) + 1
        failures[name] = count
        if count >= 2 { resting[name] = Date().addingTimeInterval(600) }
    }

    /// `work`'s result, or a timeout after `seconds` (the work is cancelled), even if the work ignores cancellation: a
    /// task group would wait for it, and the next voice with it.
    private static func within(_ seconds: TimeInterval, _ work: @escaping @Sendable () async throws -> Data) async -> Result<Data, Error> {
        do {
            return .success(try await Deadline.value(within: seconds, timeout: Failure.failed("timed out"), work))
        } catch {
            return .failure(error)
        }
    }

    /// Plays fetched audio; false if it can't be played.
    private func play(_ audio: Data, from name: String) -> Bool {
        guard let player = try? AVAudioPlayer(data: audio) else { return false }
        player.delegate = self
        player.volume = volume
        activateAudio()
        guard player.play() else { return false }
        self.player = player
        source = name
        current = player
        return true
    }

    /// The voice name under which audio at `rate` is kept: each speed is its own recording.
    nonisolated static func cached(_ voice: String, at rate: Double) -> String {
        rate == 1 ? voice : "\(voice)@\(rate)"
    }

    /// The system voice's rate for a speed: at 1 about a tenth slower than its default, for reading along.
    nonisolated static func systemRate(_ rate: Double) -> Float {
        min(max(AVSpeechUtteranceDefaultSpeechRate * 0.92 * Float(rate), AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
    }

    private func speakWithSystem(_ line: String, rate: Double) {
        let utterance = AVSpeechUtterance(string: line)
        utterance.volume = volume
        utterance.rate = Self.systemRate(rate)
        let voice = Self.bestVoiceIdentifier()
        if let voice { utterance.voice = AVSpeechSynthesisVoice(identifier: voice) }
        activateAudio()
        source = voice ?? "system"
        current = utterance
        synthesizer.speak(utterance)
        // The end is also watched for here: once a first run of the speech service missed its delegate call and
        // left the button on stop. That run also took 30 s to start, so silence counts only once it has spoken.
        let start = Date()
        watch = Task { [weak self] in
            var seen = false
            while let self, !Task.isCancelled, self.current === utterance {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled, self.current === utterance else { return }
                let speaking = self.synthesizer.isSpeaking
                seen = seen || speaking
                if Self.systemVoiceEnded(seenSpeaking: seen, isSpeaking: speaking, waited: Date().timeIntervalSince(start)) {
                    // Given up on without a sound: it must not start later on its own.
                    if !seen { self.synthesizer.stopSpeaking(at: .immediate) }
                    self.finished(utterance)
                    return
                }
            }
        }
    }

    /// Whether the system voice is done: silent after it was heard, or silent for a minute without ever starting.
    nonisolated static func systemVoiceEnded(seenSpeaking: Bool, isSpeaking: Bool, waited: TimeInterval) -> Bool {
        !isSpeaking && (seenSpeaking || waited > 60)
    }

    private func activateAudio() {
        #if os(iOS)
        // Spoken audio plays with the ring switch on silent, as a button the reader tapped should.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: .duckOthers)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
    }

    private func deactivateAudio() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    /// What ended, carried to the main actor (held, so its address can't be taken by another meanwhile).
    private struct Ended: @unchecked Sendable {
        let object: AnyObject
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let ended = Ended(object: utterance)
        Task { @MainActor in self.finished(ended.object) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let ended = Ended(object: utterance)
        Task { @MainActor in self.finished(ended.object) }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let ended = Ended(object: player)
        Task { @MainActor in self.finished(ended.object) }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let ended = Ended(object: player)
        Task { @MainActor in self.finished(ended.object) }
    }

    /// `object` ended: if it is what is being read, nothing is being read now.
    func finished(_ object: AnyObject) {
        guard object === current else { return }
        current = nil
        stopLive = nil
        watch?.cancel()
        speaking = nil
        source = nil
        player = nil
        deactivateAudio()
    }

    /// Who may read a sentence, in the order 设置 › 朗读 lists them: Edge's voices, Kokoro's, the system's.
    enum Provider: String, CaseIterable, Identifiable {
        case edge, kokoro, system

        var id: String { rawValue }
    }

    nonisolated static let orderKey = "voiceOrder"

    /// The order dragged in 设置 › 朗读; any left out (or unknown) keep their usual place after it.
    nonisolated static func order(in defaults: UserDefaults) -> [Provider] {
        var order: [Provider] = []
        for provider in (defaults.stringArray(forKey: orderKey) ?? []).compactMap(Provider.init(rawValue:)) + Provider.allCases
        where !order.contains(provider) {
            order.append(provider)
        }
        return order
    }

    /// The voices to try, in `order`, those not usable here left out; none after the system voice, which always reads.
    nonisolated static func readers(order: [Provider], edge: Reader?, kokoro: Reader?) -> [Reader] {
        var readers: [Reader] = []
        for provider in order {
            switch provider {
            case .edge: if let edge { readers.append(edge) }
            case .kokoro: if let kokoro { readers.append(kokoro) }
            case .system: return readers
            }
        }
        return readers
    }

    /// On the Mac Edge's chosen voice, when Edge is installed, and Kokoro's, when installed, in the order chosen in
    /// 设置 › 朗读 (a voice the reader doesn't want goes below the system voice); on iPhone none, so the system voice
    /// reads.
    static func configuredReaders() -> [Reader] {
        #if os(macOS)
        let edge = EdgeSpeech.application() != nil ? Reader.live(EdgeSpeech.shared.live) : nil
        let kokoro = KokoroSpeech.shared.isInstalled ? Reader.remote(KokoroSpeech.shared.remote) : nil
        let chosen = order(in: AppDefaults.store)
        return readers(order: chosen, edge: edge, kokoro: kokoro)
        #else
        return []
        #endif
    }

    /// The sentence as one line: a line break from the page would otherwise be read as a pause.
    nonisolated static func spoken(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // MARK: - Choosing the voice

    enum Quality: Int, Comparable {
        case standard = 1, enhanced, premium

        static func < (a: Quality, b: Quality) -> Bool { a.rawValue < b.rawValue }
    }

    struct Voice {
        let identifier: String
        let language: String
        let quality: Quality
        let isNovelty: Bool
    }

    /// The best English voice installed, nil if there is none (the system then reads in its default voice).
    nonisolated static func bestVoiceIdentifier() -> String? {
        let voices = AVSpeechSynthesisVoice.speechVoices().map { v in
            Voice(identifier: v.identifier, language: v.language, quality: Quality(rawValue: v.quality.rawValue) ?? .standard,
                  isNovelty: v.voiceTraits.contains(.isNoveltyVoice))
        }
        return best(among: voices, systemDefault: AVSpeechSynthesisVoice(language: "en-US")?.identifier)
    }

    /// Highest quality first, then American, then British English; among equals the system's own English voice,
    /// then the current generation (com.apple.voice.*) over the older ones that sound mechanical. Novelty voices
    /// (Bubbles, Zarvox) never.
    nonisolated static func best(among voices: [Voice], systemDefault: String?) -> String? {
        func rank(_ v: Voice) -> (Int, Int, Int, Int) {
            let accent = v.language == "en-US" ? 2 : v.language == "en-GB" ? 1 : 0
            return (v.quality.rawValue, accent, v.identifier == systemDefault ? 1 : 0, v.identifier.hasPrefix("com.apple.voice.") ? 1 : 0)
        }
        return voices.filter { $0.language.hasPrefix("en") && !$0.isNovelty }.max { rank($0) < rank($1) }?.identifier
    }
}

/// The speaker beside a sentence: reads it aloud, and stops it while it is being read or fetched. Beside it, the
/// speed, kept for every sentence after.
struct SpeakButton: View {
    let text: String
    var onStart: () -> Void = {}
    @ObservedObject private var speaker = SentenceSpeaker.shared

    var body: some View {
        let mine = speaker.speaking == text
        HStack(spacing: 4) {
            Button {
                if !mine { onStart() }
                speaker.toggle(text)
            } label: {
                if mine && speaker.loading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: mine ? "stop.circle.fill" : "speaker.wave.2.fill").foregroundStyle(Color.accentColor)
                }
            }
            .buttonStyle(.borderless)
            .help(mine ? "停止朗读" : "朗读这句话")
            .accessibilityLabel(mine ? (speaker.loading ? "取消朗读" : "停止朗读") : "朗读这句话")
            Menu {
                Picker("朗读速度", selection: $speaker.rate) {
                    ForEach(SentenceSpeaker.rates, id: \.self) { Text(SentenceSpeaker.label($0)).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                Text(SentenceSpeaker.label(speaker.rate)).font(.caption).monospacedDigit()
            }
            #if os(macOS)
            .menuStyle(.borderlessButton)
            #endif
            .fixedSize()
            .help("朗读速度")
            .accessibilityLabel("朗读速度 \(SentenceSpeaker.label(speaker.rate))")
        }
    }
}

/// A word's pronunciation (Merriam-Webster's recording), wherever it is played: one at a time, and never with a
/// sentence being read.
@MainActor
final class WordAudio {
    static let shared = WordAudio()
    /// Stops the sentence being read; tests replace it.
    var stopsSentence: () -> Void = { SentenceSpeaker.shared.stop() }
    /// A natural finish proves that the recording played, even if its queued `started` event arrives later.
    enum RecordingEvent { case started, failed, finished }
    /// A recording owns its observations until cancelled. Tests inject a driver instead of using the network.
    typealias StartRecording = @MainActor (URL, @escaping @MainActor (RecordingEvent) -> Void) -> (() -> Void)
    private let startRecording: StartRecording
    private let startupTimeout: UInt64
    private var cancelRecording: (() -> Void)?
    private var startupTask: Task<Void, Never>?
    private var generation = 0
    private var active = false
    private var started = false
    private var onStartupFailure: (@MainActor () -> Void)?

    init(startupTimeout: UInt64 = 12_000_000_000, startRecording: StartRecording? = nil) {
        self.startupTimeout = startupTimeout
        self.startRecording = startRecording ?? { url, event in
            let recording = Recording(url: url, event: event)
            recording.play()
            return { recording.stop() }
        }
    }

    var isPlaying: Bool { active }

    func play(_ url: URL) {
        begin(url, onStartupFailure: nil)
    }

    /// Failure means the recording was never heard, not that playback later ended or was stopped by the reader.
    func play(_ url: URL, onStartupFailure: @escaping @MainActor () -> Void) {
        begin(url, onStartupFailure: onStartupFailure)
    }

    /// A manually requested recording falls back to saying the word it records, not the lookup's inflected form.
    /// The recording generation owns this callback, so a stop or another tap invalidates it.
    func play(_ url: URL, word: String, speakWord: @escaping @MainActor (String) -> Void = { SentenceSpeaker.shared.speakWord($0) }) {
        play(url, onStartupFailure: { speakWord(word) })
    }

    private func begin(_ url: URL, onStartupFailure: (@MainActor () -> Void)?) {
        stop()
        stopsSentence()
        #if os(iOS)
        // The sentence's end may have just let the audio session go.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: .duckOthers)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        active = true
        self.onStartupFailure = onStartupFailure
        let token = generation
        if onStartupFailure != nil {
            startupTask = Task { [weak self, startupTimeout] in
                do { try await Task.sleep(nanoseconds: startupTimeout) } catch { return }
                guard let self, !Task.isCancelled, !self.started else { return }
                self.receive(.failed, generation: token)
            }
        }
        let cancel = startRecording(url) { [weak self] event in self?.receive(event, generation: token) }
        // A driver can fail synchronously, and its fallback can already have started another recording.
        if active, generation == token { cancelRecording = cancel } else { cancel() }
    }

    private func receive(_ event: RecordingEvent, generation token: Int) {
        guard active, generation == token else { return }
        switch event {
        case .started:
            started = true
            onStartupFailure = nil
            startupTask?.cancel()
            startupTask = nil
        case .failed:
            let failure = started ? nil : onStartupFailure
            stop()
            failure?()
        case .finished:
            // Notifications and KVO reach the main actor independently: the finish can overtake the start.
            // A natural finish must never say the word a second time.
            stop()
        }
    }

    func stop() {
        // Invalidate before cancelling: teardown itself can deliver queued player events.
        let wasActive = active
        generation += 1
        active = false
        started = false
        onStartupFailure = nil
        startupTask?.cancel()
        startupTask = nil
        let cancel = cancelRecording
        cancelRecording = nil
        cancel?()
        #if os(iOS)
        if wasActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
    }

    /// AVPlayer being ready is not evidence of audible playback; wait until it is actually playing.
    @MainActor
    private final class Recording {
        let player: AVPlayer
        var observations: [NSKeyValueObservation] = []
        var notifications: [NSObjectProtocol] = []
        let event: @MainActor (RecordingEvent) -> Void

        init(url: URL, event: @escaping @MainActor (RecordingEvent) -> Void) {
            player = AVPlayer(url: url)
            self.event = event
        }

        func play() {
            guard let item = player.currentItem else { return event(.failed) }
            observations = [
                item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                    guard item.status == .failed else { return }
                    Task { @MainActor [weak self] in self?.event(.failed) }
                },
                player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
                    guard player.timeControlStatus == .playing else { return }
                    Task { @MainActor [weak self] in self?.event(.started) }
                },
                player.observe(\.status, options: [.initial, .new]) { [weak self] player, _ in
                    guard player.status == .failed else { return }
                    Task { @MainActor [weak self] in self?.event(.failed) }
                }
            ]
            for (name, result) in [(AVPlayerItem.failedToPlayToEndTimeNotification, RecordingEvent.failed),
                                   (AVPlayerItem.didPlayToEndTimeNotification, RecordingEvent.finished)] {
                notifications.append(NotificationCenter.default.addObserver(forName: name, object: item, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.event(result) }
                })
            }
            player.play()
        }

        func stop() {
            observations.removeAll()
            notifications.forEach { NotificationCenter.default.removeObserver($0) }
            notifications.removeAll()
            player.pause()
        }
    }
}
