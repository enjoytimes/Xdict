import Foundation

/// Kokoro, read on this Mac: the voice the speaker turns to when Edge can't read (offline, or Edge failing), Bella
/// unless the reader chose another in 设置 › 朗读. scripts/install-kokoro.sh (run there by KokoroInstaller) puts it in
/// Application Support/Dict/Kokoro; without that it is simply not offered. Dict starts its server
/// (scripts/kokoro-server.py) at the first sentence and stops it after `idleLimit` without one; it ends with Dict too,
/// its input closing. Its audio comes back here, so it is kept.
@MainActor
final class KokoroSpeech {
    nonisolated static let shared = KokoroSpeech(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Dict/Kokoro", isDirectory: true))

    enum Failure: Error, Equatable {
        case failed(String)
    }

    nonisolated static let voiceKey = "kokoroVoice"
    nonisolated static let defaultVoice = "af_bella"
    /// Kokoro's English voices that read well (graded C or better by its makers); the rest are left out.
    nonisolated static let voices: [SentenceSpeaker.Choice] = [
        .init(id: "af_bella", name: "Bella", sound: "美式女声"),
        .init(id: "af_heart", name: "Heart", sound: "美式女声"),
        .init(id: "af_nicole", name: "Nicole", sound: "美式女声，轻声"),
        .init(id: "af_aoede", name: "Aoede", sound: "美式女声"),
        .init(id: "af_kore", name: "Kore", sound: "美式女声"),
        .init(id: "af_sarah", name: "Sarah", sound: "美式女声"),
        .init(id: "af_nova", name: "Nova", sound: "美式女声"),
        .init(id: "af_alloy", name: "Alloy", sound: "美式女声"),
        .init(id: "am_michael", name: "Michael", sound: "美式男声"),
        .init(id: "am_fenrir", name: "Fenrir", sound: "美式男声"),
        .init(id: "am_puck", name: "Puck", sound: "美式男声"),
        .init(id: "bf_emma", name: "Emma", sound: "英式女声"),
        .init(id: "bf_isabella", name: "Isabella", sound: "英式女声"),
        .init(id: "bm_george", name: "George", sound: "英式男声"),
        .init(id: "bm_fable", name: "Fable", sound: "英式男声"),
    ]

    nonisolated static func chosenVoice(in defaults: UserDefaults) -> String {
        SentenceSpeaker.Choice.chosen(defaults.string(forKey: voiceKey), among: voices, fallback: defaultVoice)
    }

    let directory: URL
    /// The server Dict carries; tests give the one in scripts/.
    var server = Bundle.main.url(forResource: "kokoro-server", withExtension: "py")
    var idleLimit: TimeInterval = 300
    private var process: Process?
    private var outputReader: Task<Void, Never>?
    private var input: PipeWriter?
    private var nextID = 0
    /// Sentences sent and not yet answered: who waits, and the request (sent again if the server is restarted).
    private var waiting: [Int: (continuation: CheckedContinuation<Data, Error>, request: Data)] = [:]
    private var idle: Task<Void, Never>?

    nonisolated init(directory: URL) {
        self.directory = directory
    }

    nonisolated var isInstalled: Bool {
        ["venv/bin/python", "server.py", "kokoro-v1.0.onnx", "voices-v1.0.bin"].allSatisfy {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
    }

    var isRunning: Bool { process != nil }

    /// The chosen voice.
    var remote: SentenceSpeaker.Remote { remote(voice: Self.chosenVoice(in: AppDefaults.store)) }

    /// One voice: each its own reader (a failing one rests alone) and its own recordings.
    func remote(voice: String) -> SentenceSpeaker.Remote {
        let name = Self.voices.first { $0.id == voice }?.name ?? voice
        // Starting takes about half a second, a sentence about one more.
        return SentenceSpeaker.Remote(name: "\(name) (Kokoro)", voice: "kokoro-\(voice)", deadline: 8) { [self] text, speed in
            try await synthesize(text, speed: speed, voice: voice)
        }
    }

    /// The sentence's audio (WAV) in `voice`, read at `speed` (1 is its usual pace).
    func synthesize(_ text: String, speed: Double, voice: String = KokoroSpeech.defaultVoice) async throws -> Data {
        idle?.cancel()
        defer { scheduleIdle() }
        try Task.checkCancellation()
        try launchIfNeeded()
        nextID += 1
        let id = nextID
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiting[id] = (continuation, Self.request(id: id, text: text, speed: speed, voice: voice))
                submit(id)
            }
        } onCancel: {
            Task { @MainActor in self.cancelled(id) }
        }
    }

    private func submit(_ id: Int) {
        guard let request = waiting[id]?.request, let input else { return }
        input.send(request) { [weak self] in
            MainActor.assumeIsolated {
                // Only the server it was written to counts: a replaced one's pipe failing (the request already sent
                // again to its successor) must not fail it.
                guard let self, self.input === input else { return }
                self.waiting.removeValue(forKey: id)?.continuation.resume(throwing: Failure.failed("Kokoro is not running"))
            }
        }
    }

    /// A sentence no longer wanted: the server would go on making it, and the next sentence would wait behind it. So
    /// the server is replaced (about half a second), and whatever else it had been sent is sent to the new one.
    private func cancelled(_ id: Int) {
        guard let entry = waiting.removeValue(forKey: id) else { return }
        entry.continuation.resume(throwing: CancellationError())
        guard let old = process else { return }
        process = nil
        outputReader?.cancel()
        outputReader = nil
        input?.close()
        input = nil
        old.terminate()
        guard !waiting.isEmpty else { return }
        do {
            try launchIfNeeded()
            waiting.keys.sorted().forEach(submit)
        } catch {
            failAll(error)
        }
    }

    private func failAll(_ error: Error) {
        let waiting = waiting
        self.waiting = [:]
        waiting.values.forEach { $0.continuation.resume(throwing: error) }
    }

    func shutdown() {
        idle?.cancel()
        guard let process else { return }
        // At the end of its input the server ends.
        input?.close()
        process.terminate()
        stopped(process)
    }

    private func launchIfNeeded() throws {
        guard process == nil else { return }
        guard isInstalled else { throw Failure.failed("Kokoro is not installed") }
        let process = Process()
        process.executableURL = directory.appendingPathComponent("venv/bin/python")
        process.arguments = Self.serverArguments(directory: directory, bundled: server)
        process.environment = SpeechEnvironment.make()
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] ended in
            // Allow a bounded drain for any final stdout line flushed right before exit, without hanging forever
            // if a descendant process inherited stdout and keeps the pipe open.
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard let self, self.process === ended else { return }
                self.outputReader?.cancel()
                self.outputReader = nil
                self.stopped(ended)
            }
        }
        try process.run()
        self.process = process
        input = PipeWriter(stdin.fileHandleForWriting)
        let output = stdout.fileHandleForReading
        outputReader = Task { [weak self] in
            for await line in ClaudeCode.lines(of: output) {
                // A replaced server's last words are not answers: what it had been sent was sent again.
                guard let answer = Self.answer(line), let self, self.process === process else { continue }
                self.waiting.removeValue(forKey: answer.id)?.continuation.resume(with: answer.result)
            }
            self?.stopped(process)
        }
    }

    /// The server is gone (or going): what waited on it fails, and the next sentence starts it again.
    private func stopped(_ ended: Process) {
        guard process === ended else { return }
        process = nil
        outputReader?.cancel()
        outputReader = nil
        input = nil
        idle?.cancel()
        failAll(Failure.failed("Kokoro stopped"))
    }

    private func scheduleIdle() {
        idle?.cancel()
        guard process != nil, waiting.isEmpty else { return }
        let limit = idleLimit
        idle = Task {
            try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
            guard !Task.isCancelled, waiting.isEmpty else { return }
            shutdown()
        }
    }

    /// The server Dict carries, so it is always the one this Dict speaks to (an install keeps the server of its
    /// day); the installed copy where Dict has none (tests, `swift run`). Either reads the model from `directory`.
    nonisolated static func serverArguments(directory: URL, bundled: URL?) -> [String] {
        [(bundled ?? directory.appendingPathComponent("server.py")).path, directory.path]
    }

    nonisolated static func request(id: Int, text: String, speed: Double, voice: String) -> Data {
        let request: [String: Any] = ["id": id, "text": text, "speed": speed, "voice": voice]
        var line = (try? JSONSerialization.data(withJSONObject: request)) ?? Data()
        line.append(0x0A)
        return line
    }

    /// A line of the server's that answers a request: its id and the audio, or why there is none.
    nonisolated static func answer(_ line: String) -> (id: Int, result: Result<Data, Error>)? {
        guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let id = json["id"] as? Int else { return nil }
        if let wav = json["wav"] as? String, let audio = Data(base64Encoded: wav) { return (id, .success(audio)) }
        return (id, .failure(Failure.failed(json["error"] as? String ?? "no audio")))
    }
}
