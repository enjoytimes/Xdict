import AppKit
import Foundation

/// Edge's online voices on the Mac without an account: Microsoft Edge, installed by the reader, reads the sentence in
/// one of its own "Microsoft … Online (Natural)" voices (Jenny unless the reader chose another in 设置 › 朗读) through
/// the Web Speech API, as any web page may ask it to. Dict runs that
/// Edge headless, on a profile of its own (never the reader's windows or profile), and talks to it over a pipe
/// (--remote-debugging-pipe), so no port is opened. It quits after `idleLimit` without a sentence, and with Dict; if
/// Dict ends any other way, the pipe closes and Edge quits by itself. Used once Edge is installed, where 设置 › 朗读's
/// order puts it: the sentence goes to Microsoft, as with Edge's own Read Aloud. No audio comes back to Dict, so
/// nothing is kept.
@MainActor
final class EdgeSpeech {
    static let shared = EdgeSpeech(profile: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Dict/EdgeSpeech", isDirectory: true))
    nonisolated static let voiceKey = "edgeVoice"
    nonisolated static let defaultVoice = "Jenny"
    /// Edge's online voices for American, British and Australian English, children's left out. The id is the name
    /// Edge gives it, "Microsoft <id> Online (Natural) - …".
    nonisolated static let voices: [SentenceSpeaker.Choice] = [
        .init(id: "Jenny", name: "Jenny", sound: "美式女声"),
        .init(id: "Aria", name: "Aria", sound: "美式女声"),
        .init(id: "Ava", name: "Ava", sound: "美式女声"),
        .init(id: "Emma", name: "Emma", sound: "美式女声"),
        .init(id: "Michelle", name: "Michelle", sound: "美式女声"),
        .init(id: "Andrew", name: "Andrew", sound: "美式男声"),
        .init(id: "Brian", name: "Brian", sound: "美式男声"),
        .init(id: "Guy", name: "Guy", sound: "美式男声"),
        .init(id: "Christopher", name: "Christopher", sound: "美式男声"),
        .init(id: "Eric", name: "Eric", sound: "美式男声"),
        .init(id: "Roger", name: "Roger", sound: "美式男声"),
        .init(id: "Steffan", name: "Steffan", sound: "美式男声"),
        .init(id: "Sonia", name: "Sonia", sound: "英式女声"),
        .init(id: "Libby", name: "Libby", sound: "英式女声"),
        .init(id: "Ryan", name: "Ryan", sound: "英式男声"),
        .init(id: "Thomas", name: "Thomas", sound: "英式男声"),
        .init(id: "Natasha", name: "Natasha", sound: "澳式女声"),
    ]

    nonisolated static func chosenVoice(in defaults: UserDefaults) -> String {
        SentenceSpeaker.Choice.chosen(defaults.string(forKey: voiceKey), among: voices, fallback: defaultVoice)
    }

    /// How Edge's name for the voice begins.
    nonisolated static func pageVoice(_ voice: String) -> String {
        "Microsoft \(voice) Online (Natural)"
    }
    /// A little slower than her default, for reading along: the page's rate at speed 1.
    nonisolated static let rate = 0.95

    nonisolated static func pageRate(_ speed: Double) -> Double {
        rate * speed
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// Edge's own profile for this; set before it starts (the probe uses one apart from the installed Dict's).
    var profile: URL
    var idleLimit: TimeInterval = 300
    /// The Edge this started, until it has exited.
    private(set) var processIdentifier: pid_t?
    private var toEdge: PipeWriter?
    /// Kept here: a handle nothing holds is closed, and Edge's answers with it.
    private var fromEdge: FileHandle?
    private var buffer = Data()
    private var nextID = 0
    private var replies: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var session: String?
    /// Edge's online English voices, once it has listed them: Edge is ready.
    private var voices: [String]?
    private var starting: Task<[String], Error>?
    private var sentence = 0
    /// The sentence being read, who is told about it, and whether Edge has started reading it.
    private var reading: (id: Int, events: (SentenceSpeaker.LiveEvent) -> Void, started: Bool)?
    private var idle: Task<Void, Never>?
    /// Edges started here that haven't been reaped yet: only these are ever killed (a reaped pid may be another
    /// process's by then). Reaped only on the main queue, where they are killed, so neither can come between.
    private var unreaped: Set<pid_t> = []

    init(profile: URL) {
        self.profile = profile
    }

    var isRunning: Bool { processIdentifier != nil }

    nonisolated static func application() -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.microsoft.edgemac")
    }

    /// The chosen voice.
    var live: SentenceSpeaker.Live { live(voice: Self.chosenVoice(in: AppDefaults.store)) }

    /// One voice, a reader of its own: one Edge lacks fails (and rests) alone.
    func live(voice: String) -> SentenceSpeaker.Live {
        // Starting Edge (about a second, more the first time) takes longer than asking one already running.
        SentenceSpeaker.Live(name: "\(voice) (Edge)", deadline: voices == nil ? 6 : 3,
                             speak: { [weak self] text, speed, events in self?.speak(text, speed: speed, voice: voice, events: events) },
                             cancel: { [weak self] in self?.cancel() })
    }

    func speak(_ text: String, speed: Double = 1, voice: String = EdgeSpeech.defaultVoice,
               events: @escaping (SentenceSpeaker.LiveEvent) -> Void) {
        sentence += 1
        let id = sentence
        reading = (id, events, false)
        idle?.cancel()
        Task {
            // Stopped before this ran (speak, then cancel at once): Edge isn't started for nothing.
            guard reading?.id == id else { return }
            do {
                _ = try await start()
                guard reading?.id == id else { return }
                try await evaluate(Self.speakExpression(id: id, text: text, rate: Self.pageRate(speed), voice: Self.pageVoice(voice)))
            } catch {
                guard reading?.id == id else { return }
                reading = nil
                events(.failed("\(error)"))
                scheduleIdle()
            }
        }
    }

    func cancel() {
        // Not started yet: its stop could reach Edge after the sound began, under the voice reading instead. Closing
        // Edge stops it for certain; the next sentence starts it again.
        if let reading, !reading.started {
            self.reading = nil
            shutdown()
            return
        }
        reading = nil
        if voices != nil { Task { try? await evaluate("dictCancel()") } }
        scheduleIdle()
    }

    /// Starts Edge, if it isn't running, and waits for it to list its online voices; their names.
    func start() async throws -> [String] {
        if let voices { return voices }
        if starting == nil {
            starting = Task {
                defer { starting = nil }
                do {
                    let found = try await launch()
                    voices = found
                    scheduleIdle()
                    return found
                } catch {
                    shutdown()
                    throw error
                }
            }
        }
        return try await starting!.value
    }

    /// Closes Edge: asked to quit, then killed if it is still running a few seconds later.
    func shutdown() {
        idle?.cancel()
        guard let pid = processIdentifier else { return }
        toEdge?.send(Self.message(id: 0, method: "Browser.close", params: [:], session: nil))
        stopped("Edge was closed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            MainActor.assumeIsolated {
                if self?.unreaped.contains(pid) == true { kill(pid, SIGKILL) }
            }
        }
    }

    // MARK: - Running Edge

    /// The profile the probe gives Edge: one in the temporary folder, its own unless `path` names another there.
    /// Nil for anywhere else, so a probe can never be pointed at the reader's own Edge profile, its own one included
    /// (a link left in its place).
    nonisolated static func probeProfile(_ path: String?, in temporary: URL = FileManager.default.temporaryDirectory) -> URL? {
        let url = path.map { URL(fileURLWithPath: $0).standardizedFileURL } ?? temporary.appendingPathComponent("dict-probe-edge")
        // Compared with links followed: a link in the temporary folder can lead anywhere.
        let folder = temporary.resolvingSymlinksInPath().path
        let resolved = url.resolvingSymlinksInPath().path
        return resolved.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/") ? url : nil
    }

    nonisolated static func arguments(profile: URL) -> [String] {
        ["--headless=new", "--remote-debugging-pipe", "--user-data-dir=\(profile.path)", "--no-first-run",
         "--no-default-browser-check", "--disable-sync", "--disable-extensions", "--use-mock-keychain",
         // A page may only speak after a click, otherwise; here nobody clicks.
         "--autoplay-policy=no-user-gesture-required", "about:blank"]
    }

    private func launch() async throws -> [String] {
        guard let app = Self.application(), let executable = Bundle(url: app)?.executableURL else {
            throw Failure(description: "Edge is not installed")
        }
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let pid = try spawn(executable)
        let watchdog = Task {
            try await Task.sleep(nanoseconds: 15_000_000_000)
            if voices == nil, processIdentifier == pid { shutdown() }
        }
        defer { watchdog.cancel() }
        let target = try await call("Target.createTarget", ["url": "about:blank"])
        guard let targetID = target["targetId"] as? String else { throw Failure(description: "no page") }
        let attached = try await call("Target.attachToTarget", ["targetId": targetID, "flatten": true])
        guard let session = attached["sessionId"] as? String else { throw Failure(description: "no session") }
        self.session = session
        _ = try await call("Runtime.addBinding", ["name": "dictSpeechEvent"], session: session)
        let ready = try await call("Runtime.evaluate", ["expression": Self.pageScript, "awaitPromise": true, "returnByValue": true],
                                   session: session)
        guard ready["exceptionDetails"] == nil, let voices = (ready["result"] as? [String: Any])?["value"] as? [String] else {
            throw Failure(description: "no online voices")
        }
        return voices
    }

    /// Starts Edge with the pipe on its fds 3 (what it reads) and 4 (what it writes), and nothing else of Dict's.
    private func spawn(_ executable: URL) throws -> pid_t {
        var commands: [Int32] = [0, 0], answers: [Int32] = [0, 0]
        guard pipe(&commands) == 0 else { throw Failure(description: "pipe") }
        guard pipe(&answers) == 0 else {
            close(commands[0]); close(commands[1])
            throw Failure(description: "pipe")
        }
        // Moved above 4 first: a pipe end that is itself fd 3 or 4 would be overwritten by the other's dup2.
        func high(_ fd: inout Int32) {
            guard fd <= 4 else { return }
            let moved = fcntl(fd, F_DUPFD_CLOEXEC, 10)
            close(fd)
            fd = moved
        }
        high(&commands[0]); high(&commands[1]); high(&answers[0]); high(&answers[1])
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, commands[0], 3)
        posix_spawn_file_actions_adddup2(&actions, answers[1], 4)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Every other descriptor is closed in Edge.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        let argv = ([executable.path] + Self.arguments(profile: profile)).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        let envp = SpeechEnvironment.make().sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { envp.forEach { free($0) } }
        var pid: pid_t = 0
        let status = posix_spawn(&pid, executable.path, &actions, &attributes, argv, envp)
        close(commands[0])
        close(answers[1])
        guard status == 0 else {
            close(commands[1]); close(answers[0])
            throw Failure(description: "Edge did not start (\(status))")
        }
        processIdentifier = pid
        unreaped.insert(pid)
        toEdge = PipeWriter(FileHandle(fileDescriptor: commands[1], closeOnDealloc: true))
        let fromEdge = FileHandle(fileDescriptor: answers[0], closeOnDealloc: true)
        self.fromEdge = fromEdge
        fromEdge.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.received(data, from: pid) } }
        }
        // Waits for Edge to exit without reaping it: it stays a zombie, holding its pid, until reaped on the main queue.
        DispatchQueue.global().async { [weak self] in
            var info = siginfo_t()
            while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == -1, errno == EINTR {}
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.reaped(pid) } }
        }
        return pid
    }

    private func reaped(_ pid: pid_t) {
        var status: Int32 = 0
        waitpid(pid, &status, WNOHANG)
        unreaped.remove(pid)
        if processIdentifier == pid { stopped("Edge quit") }
    }

    /// Edge is gone or going: whatever waited on it fails.
    private func stopped(_ reason: String) {
        idle?.cancel()
        processIdentifier = nil
        toEdge?.close()
        toEdge = nil
        fromEdge?.readabilityHandler = nil
        fromEdge = nil
        buffer = Data()
        session = nil
        voices = nil
        let replies = replies
        self.replies = [:]
        replies.values.forEach { $0.resume(throwing: Failure(description: reason)) }
        if let reading {
            self.reading = nil
            reading.events(.failed(reason))
        }
    }

    private func scheduleIdle() {
        idle?.cancel()
        guard processIdentifier != nil else { return }
        let limit = idleLimit
        idle = Task {
            try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
            guard !Task.isCancelled, reading == nil else { return }
            shutdown()
        }
    }

    // MARK: - Talking to Edge (Chrome DevTools Protocol, one JSON message per null byte)

    private func call(_ method: String, _ params: [String: Any] = [:], session: String? = nil) async throws -> [String: Any] {
        guard let toEdge else { throw Failure(description: "Edge is not running") }
        nextID += 1
        let id = nextID
        return try await withCheckedThrowingContinuation { continuation in
            replies[id] = continuation
            toEdge.send(Self.message(id: id, method: method, params: params, session: session)) { [weak self] in
                MainActor.assumeIsolated {
                    self?.replies.removeValue(forKey: id)?.resume(throwing: Failure(description: "Edge is not running"))
                }
            }
        }
    }

    private func evaluate(_ expression: String) async throws {
        let result = try await call("Runtime.evaluate", ["expression": expression], session: session)
        if result["exceptionDetails"] != nil { throw Failure(description: "the page refused") }
    }

    private func received(_ data: Data, from pid: pid_t) {
        guard pid == processIdentifier else { return }
        guard !data.isEmpty else {
            shutdown()
            return
        }
        buffer.append(data)
        for frame in Self.frames(&buffer) {
            guard let message = try? JSONSerialization.jsonObject(with: frame) as? [String: Any] else { continue }
            if let id = message["id"] as? Int, let reply = replies.removeValue(forKey: id) {
                if let error = message["error"] as? [String: Any] {
                    reply.resume(throwing: Failure(description: error["message"] as? String ?? "error"))
                } else {
                    reply.resume(returning: message["result"] as? [String: Any] ?? [:])
                }
            } else if message["method"] as? String == "Runtime.bindingCalled",
                      let params = message["params"] as? [String: Any], params["name"] as? String == "dictSpeechEvent",
                      let payload = params["payload"] as? String, let said = Self.event(fromPayload: payload),
                      let reading, reading.id == said.id {
                if said.event == .started {
                    self.reading?.started = true
                } else {
                    self.reading = nil
                    scheduleIdle()
                }
                reading.events(said.event)
            }
        }
    }

    nonisolated static func message(id: Int, method: String, params: [String: Any], session: String?) -> Data {
        var message: [String: Any] = ["id": id, "method": method, "params": params]
        if let session { message["sessionId"] = session }
        var data = (try? JSONSerialization.data(withJSONObject: message)) ?? Data()
        data.append(0)
        return data
    }

    /// The whole messages at the front of `buffer`, taken out of it; a message not yet complete stays.
    nonisolated static func frames(_ buffer: inout Data) -> [Data] {
        var frames: [Data] = []
        while let end = buffer.firstIndex(of: 0) {
            frames.append(Data(buffer[buffer.startIndex..<end]))
            buffer = Data(buffer[(end + 1)...])
        }
        return frames
    }

    // MARK: - The page

    /// The sentence as the page reads it: the text and the voice as JSON strings, which are also JavaScript ones.
    nonisolated static func speakExpression(id: Int, text: String, rate: Double, voice: String) -> String {
        func literal(_ string: String) -> String {
            (try? JSONSerialization.data(withJSONObject: string, options: [.fragmentsAllowed]))
                .map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
        }
        return "dictSpeak(\(id), \(literal(text)), \(rate), \(literal(voice)))"
    }

    nonisolated static func event(fromPayload payload: String) -> (id: Int, event: SentenceSpeaker.LiveEvent)? {
        guard let json = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
              let id = json["id"] as? Int else { return nil }
        switch json["event"] as? String {
        case "start": return (id, .started)
        case "end": return (id, .ended)
        case "error": return (id, .failed(json["detail"] as? String ?? "error"))
        default: return nil
        }
    }

    /// Run once in Edge's blank page: `dictSpeak(id, text, rate, voice)` reads with the online voice whose name
    /// begins with `voice`, `dictCancel()` stops; each says through `dictSpeechEvent` when the sentence starts, ends or
    /// fails. A sentence cut off by the next one, or stopped, says nothing more. Its value is the names of Edge's
    /// online English voices, once Edge has listed them (it fetches them from Microsoft).
    nonisolated static let pageScript = """
        (() => {
          const report = (id, event, detail) => dictSpeechEvent(JSON.stringify({id, event, detail: detail || null}));
          let current = 0;
          const online = () => speechSynthesis.getVoices().filter(v => v.name.includes(' Online (Natural)') && v.lang.startsWith('en'));
          globalThis.dictSpeak = (id, text, rate, name) => {
            current = id;
            speechSynthesis.cancel();
            const voice = speechSynthesis.getVoices().find(v => v.name.startsWith(name));
            if (!voice) return report(id, 'error', 'no voice ' + name);
            const u = new SpeechSynthesisUtterance(text);
            u.voice = voice;
            u.lang = voice.lang;
            u.rate = rate;
            u.onstart = () => { if (current === id) report(id, 'start'); };
            u.onend = () => { if (current === id) report(id, 'end'); };
            u.onerror = e => { if (current === id) report(id, 'error', e.error); };
            speechSynthesis.speak(u);
          };
          globalThis.dictCancel = () => {
            current = 0;
            speechSynthesis.cancel();
          };
          return new Promise((resolve, reject) => {
            const listed = () => online().map(v => v.name);
            if (listed().length) return resolve(listed());
            speechSynthesis.onvoiceschanged = () => { if (listed().length) resolve(listed()); };
            setTimeout(() => listed().length ? resolve(listed()) : reject(new Error('no online voices')), 5000);
          });
        })()
        """
}
