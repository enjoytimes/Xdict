import Foundation

/// Runs the explanation through the locally installed, logged-in Claude Code CLI in headless mode
/// (`claude -p`), so it counts against the user's Claude subscription. Dict never reads Claude Code's
/// credentials; the CLI makes the request itself.
enum ClaudeCode {
    static let modelKey = "claudeCodeModel"
    static let defaultModel = "claude-sonnet-5-5"
    /// The models 设置 › 释义 offers, the default first. Not Fable 5.1: Claude Code asks extra usage credits for it,
    /// beyond the subscription.
    static let models: [(id: String, name: String)] = [
        ("claude-sonnet-5-5", "Claude Sonnet 5.5"),
        ("claude-opus-5-5", "Claude Opus 5.5"),
        ("claude-haiku-4-5-20251001", "Claude Haiku 4.5"),
    ]
    /// How hard the model thinks: the reader asked for medium (low was quicker, and shallower).
    static let effort = "medium"

    /// The chosen model, or the default when none (or one no longer offered) is stored.
    static func model(in defaults: UserDefaults) -> String {
        defaults.string(forKey: modelKey).flatMap { id in models.first { $0.id == id }?.id } ?? defaultModel
    }

    static var displayName: String {
        let id = model(in: AppDefaults.store)
        return "\(models.first { $0.id == id }?.name ?? id)（Claude Code）"
    }

    enum ClaudeCodeError: LocalizedError {
        case notFound, failed(String)

        var errorDescription: String? {
            switch self {
            case .notFound: return "没有找到 Claude Code（claude 命令）"
            case let .failed(message): return "Claude Code：\(message)"
            }
        }
    }

    static var executablePath: String? {
        [NSHomeDirectory() + "/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Flags that keep the lookup a single, tool-less model call: no tools, MCP servers, user/project
    /// settings (plugins and their hooks), skills, or saved session. `--bare` is not used because it
    /// only accepts an API key, which would bypass the subscription.
    static func arguments(system: String, model: String = ClaudeCode.model(in: AppDefaults.store)) -> [String] {
        ["-p", "--model", model, "--effort", effort,
         "--tools", "", "--strict-mcp-config", "--setting-sources", "",
         "--no-session-persistence", "--disable-slash-commands",
         "--system-prompt", system,
         // Streamed input lets the CLI start up before the message is ready (it reads plain stdin to the end first).
         "--input-format", "stream-json",
         "--output-format", "stream-json", "--include-partial-messages", "--verbose"]
    }

    /// A lookup that hangs (network, CLI update prompt) falls back to the local model instead of spinning forever.
    static let timeout: TimeInterval = 45
    /// How long the launched CLI waits for its message while the dictionary candidates are gathered.
    static let preparationTimeout: TimeInterval = Explainer.preparationTimeout
    /// How long a CLI asked to stop (SIGTERM) has before it is killed.
    static let killGrace: TimeInterval = 2

    /// Only what the CLI needs to find its own login and config. Inherited variables such as
    /// ANTHROPIC_API_KEY, ANTHROPIC_AUTH_TOKEN, ANTHROPIC_BASE_URL or provider switches would silently
    /// route the request (and the selected text) somewhere other than the subscription. PATH reaches Homebrew's
    /// directories: an npm-installed `codex` is a `#!/usr/bin/env node` launcher, and node is installed beside it.
    static var environment: [String: String] {
        let inherited = ProcessInfo.processInfo.environment
        var env = ["HOME": NSHomeDirectory(), "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"]
        for name in ["USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL"] { env[name] = inherited[name] }
        return env
    }

    /// Owns the child process so cancellation and launch can't race: once cancelled, it is never started,
    /// and a running one is terminated.
    final class Child: @unchecked Sendable {
        let process = Process()
        private let lock = NSLock()
        private var cancelled = false

        func start() throws -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !cancelled else { return false }
            try process.run()
            return true
        }

        /// Asks the CLI to stop, and kills it if it is still running after `killGrace` (it may ignore SIGTERM).
        func cancel() {
            lock.lock()
            defer { lock.unlock() }
            cancelled = true
            guard process.isRunning else { return }
            process.terminate()
            let process = process
            DispatchQueue.global().asyncAfter(deadline: .now() + killGrace) {
                // `isRunning` first: once the child is reaped, its pid may belong to another process.
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
    }

    /// `work`'s value, or `PreparationTimeout` once `seconds` pass even if `work` never returns.
    static func value<T>(within seconds: TimeInterval, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await Deadline.value(within: seconds, timeout: PreparationTimeout(seconds: seconds), work)
    }

    static func stream(system: String, user: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in events(system: system, user: { user }, extraArguments: []) {
                        if case let .text(text) = event { continuation.yield(text) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// One schema-constrained answer: `--json-schema` makes the CLI return it as `structured_output`.
    static func structured(system: String, user: @escaping @Sendable () async throws -> String,
                           schema: [String: Any]) async throws -> [String: Any] {
        let schemaText = String(decoding: try JSONSerialization.data(withJSONObject: schema), as: UTF8.self)
        for try await event in events(system: system, user: user, extraArguments: ["--json-schema", schemaText]) {
            if case let .finished(payload) = event, let payload,
               let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] {
                return object
            }
        }
        throw ClaudeCodeError.failed("没有返回结构化结果")
    }

    /// One stream-json user message: what the CLI expects on stdin with `--input-format stream-json`.
    static func inputLine(_ user: String) -> Data {
        let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": user]]
        var data = (try? JSONSerialization.data(withJSONObject: message)) ?? Data()
        data.append(0x0A)
        return data
    }

    /// A CLI that answers one message: Claude Code, or another run the same way (Codex). How it is started, how
    /// the message is written to it, how its output lines read, and the errors it fails with.
    struct Command: Sendable {
        let executable: String?
        let arguments: [String]
        let environment: [String: String]
        let input: @Sendable (String) -> Data
        let parse: @Sendable (String) throws -> Event?
        let notFound: Error
        let failed: @Sendable (String) -> Error
    }

    /// Runs Claude Code. It is launched at once; `user` is awaited after the launch, so the CLI's startup overlaps it.
    /// - Parameters:
    ///   - responseTimeout: from the moment the message is sent; the wait for `user` has its own limit.
    ///   - executable: the CLI to run (tests pass a stand-in).
    static func events(system: String, user: @escaping @Sendable () async throws -> String,
                       extraArguments: [String], executable: String? = executablePath,
                       responseTimeout: TimeInterval = timeout,
                       preparationTimeout: TimeInterval = preparationTimeout) -> AsyncThrowingStream<Event, Error> {
        let command = Command(executable: executable, arguments: arguments(system: system) + extraArguments, environment: environment,
                              input: inputLine, parse: parse, notFound: ClaudeCodeError.notFound,
                              failed: { ClaudeCodeError.failed($0) })
        return run(command, user: user, responseTimeout: responseTimeout, preparationTimeout: preparationTimeout)
    }

    /// Runs `command` for one answer: its text as it comes, and `.finished` once it says it is done.
    static func run(_ command: Command, user: @escaping @Sendable () async throws -> String,
                    responseTimeout: TimeInterval = timeout,
                    preparationTimeout: TimeInterval = preparationTimeout,
                    onStage: @escaping @Sendable (String) -> Void = { _ in },
                    finishOnTurnCompleted: Bool = false) -> AsyncThrowingStream<Event, Error> {
        AsyncThrowingStream { continuation in
            guard let path = command.executable else {
                continuation.finish(throwing: command.notFound)
                return
            }
            let child = Child()
            let process = child.process
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = command.arguments
            // A neutral working directory keeps project CLAUDE.md (or AGENTS.md) files out of the request.
            process.currentDirectoryURL = FileManager.default.temporaryDirectory
            process.environment = command.environment
            let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
            process.standardInput = stdin
            process.standardOutput = stdout
            process.standardError = stderr

            let task = Task {
                /// Stops the CLI after `seconds`, and if its output still hasn't ended a little later (a child of the
                /// CLI can hold it open after the CLI is killed), ends the answer anyway.
                func limit(_ seconds: TimeInterval) -> Task<Void, Error> {
                    Task.detached {
                        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                        child.cancel()
                        try await Task.sleep(nanoseconds: UInt64((killGrace + 1) * 1_000_000_000))
                        continuation.finish(throwing: command.failed("超过 \(Int(responseTimeout)) 秒未完成"))
                    }
                }
                // Gathering the message (dictionary requests) has its own limit; the model's starts when it is sent.
                var deadline: Task<Void, Error>?
                defer { deadline?.cancel() }
                do {
                    guard try child.start() else { throw CancellationError() }
                    onStage("processLaunched")
                    // Drained concurrently: a full, unread stderr pipe would block the child forever. Started only
                    // once the child runs; before that nothing would ever close the pipe.
                    // Read as it comes, never waited on to the end: a child the CLI left behind can hold stderr open
                    // for as long as it lives.
                    let errors = ErrorOutput(stderr.fileHandleForReading)
                    defer { errors.stop() }
                    // Raced, not just limited: a message that never comes must not leave this waiting, and nothing
                    // is written to a CLI already stopped (that raises SIGPIPE).
                    let message = try await value(within: preparationTimeout, user)
                    onStage("questionReady")
                    // Started before the write: a CLI stuck before reading its message (an update prompt) blocks a
                    // write bigger than the pipe holds, and only stopping it ends the write, which then fails.
                    deadline = limit(responseTimeout)
                    // Read from before the write: a CLI that prints a long banner before reading its message (an update
                    // notice) would otherwise wait on its full output while this waits on its full input.
                    let output = lines(of: stdout.fileHandleForReading)
                    _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                    do {
                        try stdin.fileHandleForWriting.write(contentsOf: command.input(message))
                        try stdin.fileHandleForWriting.close()
                    } catch {
                        // Stopped by that limit, or gone before reading (what it said on stderr tells which).
                        let detail = await errors.text(within: 0.3)
                        throw command.failed(detail.isEmpty ? "没有读取问题就退出了" : String(detail.prefix(200)))
                    }
                    onStage("sent")
                    var finished = false
                    for await line in output {
                        switch try command.parse(line) {
                        case let .text(text): onStage("firstOutput"); continuation.yield(.text(text))
                        case let .finished(payload):
                            finished = true
                            onStage("turnCompleted")
                            continuation.yield(.finished(payload))
                            if finishOnTurnCompleted {
                                // Codex's turn.completed is its success boundary. Its process may spend another
                                // 1–2 seconds shutting down; that work needn't hold an already completed answer.
                                child.cancel()
                                continuation.finish()
                                return
                            }
                        case .none: break
                        }
                    }
                    while process.isRunning { try await Task.sleep(nanoseconds: 20_000_000) }
                    onStage("processExited")
                    if Task.isCancelled { throw CancellationError() }
                    if !finished || process.terminationStatus != 0 {
                        let detail = await errors.text(within: 0.3)
                        let reason = process.terminationReason == .uncaughtSignal ? "超过 \(Int(responseTimeout)) 秒未完成" : "退出码 \(process.terminationStatus)"
                        throw command.failed(detail.isEmpty ? reason : String(detail.prefix(200)))
                    }
                    continuation.finish()
                } catch {
                    child.cancel()
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                child.cancel()
                task.cancel()
            }
        }
    }

    /// The lines of a pipe as they arrive, read on the pipe's own dispatch source. `FileHandle.bytes` reads every
    /// handle in the process on one shared queue: while one CLI is silent (or a child it left holds its output
    /// open), every other CLI's lines wait behind it, the sense choice behind the explanation's next chunk.
    static func lines(of handle: FileHandle) -> AsyncStream<String> {
        AsyncStream { continuation in
            final class Buffer: @unchecked Sendable { var data = Data(); var scanned = 0 }
            let buffer = Buffer()
            func emit(_ line: Data) {
                var text = String(decoding: line, as: UTF8.self)
                if text.hasSuffix("\r") { text.removeLast() }
                continuation.yield(text)
            }
            // Called serially for this handle; at the end of the file it gets no data.
            handle.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty else {
                    if !buffer.data.isEmpty { emit(buffer.data) }
                    handle.readabilityHandler = nil
                    continuation.finish()
                    return
                }
                buffer.data.append(data)
                var searchFrom = buffer.data.startIndex + buffer.scanned
                while let newline = buffer.data[searchFrom...].firstIndex(of: 0x0A) {
                    emit(buffer.data[buffer.data.startIndex..<newline])
                    buffer.data.removeSubrange(buffer.data.startIndex...newline)
                    searchFrom = buffer.data.startIndex
                }
                buffer.scanned = buffer.data.count
            }
            continuation.onTermination = { _ in handle.readabilityHandler = nil }
        }
    }

    /// What a CLI writes to stderr (the first 2000 bytes), read as it arrives on the pipe's own dispatch source.
    /// Its end may never come, so the text is taken once the CLI has exited, after a short wait for the end.
    final class ErrorOutput: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private var ended = false
        private let handle: FileHandle

        init(_ handle: FileHandle) {
            self.handle = handle
            handle.readabilityHandler = { [weak self] handle in
                let chunk = handle.availableData
                guard let self else { return }
                self.lock.lock()
                defer { self.lock.unlock() }
                if chunk.isEmpty {
                    self.ended = true
                    handle.readabilityHandler = nil
                } else if self.data.count < 2000 {
                    self.data.append(chunk.prefix(2000 - self.data.count))
                }
            }
        }

        /// What arrived, once stderr has ended or `seconds` have passed; reading stops either way.
        func text(within seconds: TimeInterval) async -> String {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end, !isEnded { try? await Task.sleep(nanoseconds: 20_000_000) }
            stop()
            return lock.withLock { String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        }

        private var isEnded: Bool { lock.withLock { ended } }

        func stop() { handle.readabilityHandler = nil }
    }

    /// Streamed text, or the final result with its `structured_output` (JSON) when a schema was given.
    enum Event: Equatable { case text(String), finished(Data?) }

    /// One line of `--output-format stream-json`: streamed text, the final result, or nothing of interest.
    /// An error result throws.
    static func parse(_ line: String) throws -> Event? {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return nil }
        switch type {
        case "stream_event":
            guard let event = obj["event"] as? [String: Any], event["type"] as? String == "content_block_delta",
                  let delta = event["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                  let text = delta["text"] as? String else { return nil }
            return .text(text)
        case "result":
            if obj["is_error"] as? Bool == true {
                let message = obj["result"] as? String ?? (obj["subtype"] as? String ?? "error")
                throw ClaudeCodeError.failed(String(message.prefix(200)))
            }
            let structured = obj["structured_output"].flatMap { value -> Data? in
                guard JSONSerialization.isValidJSONObject(value) else { return nil }
                return try? JSONSerialization.data(withJSONObject: value)
            }
            return .finished(structured)
        default:
            return nil
        }
    }
}
