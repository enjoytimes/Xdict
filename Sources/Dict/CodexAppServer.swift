import Foundation

/// One private stdio server, fresh ephemeral thread per lookup. The CLI owns authentication. Requests share a
/// connection, never conversation history. No socket, credential copying, or model tools are exposed by Dict.
actor CodexAppServer {
    static let shared = CodexAppServer()
    enum ServerError: LocalizedError {
        case unavailable(LookupTiming.Reason), failed(LookupTiming.Reason)
        var errorDescription: String? {
            switch self {
            case let .unavailable(reason), let .failed(reason):
                switch reason {
                case .turnFailed: return "Codex：请求未能完成，请检查额度或稍后重试。"
                case .turnTimeout, .turnStartTimeout, .requestTimeout: return "Codex：请求超时，请稍后重试。"
                case .rpcRejected: return "Codex：服务拒绝了请求，请检查 Codex 状态。"
                case .modelRerouted: return "Codex：服务端更换了模型，已停止本次查词。"
                case .emptyResult: return "Codex：没有返回完整结果。"
                default: return "Codex：app-server 不可用（\(reason.rawValue)）。"
                }
            }
        }
    }

    // Also owns connections still initializing: applicationWillTerminate cannot await this actor.
    private nonisolated let processes = ProcessRegistry()
    private let idleLimit: TimeInterval

    private var connection: Connection?
    private var retiredConnections: [ObjectIdentifier: Connection] = [:]
    private var opening: Task<Connection, Error>?
    private var generation = 0
    private var unavailableUntil: TimeInterval = 0
    private var cooldownReason: LookupTiming.Reason = .unknown
    private let executable: String?
    private let arguments: [String]?

    init(executable: String? = Codex.executablePath, arguments: [String]? = nil, idleLimit: TimeInterval = 600) {
        self.executable = executable
        self.arguments = arguments
        self.idleLimit = idleLimit
    }

    /// Terminal shutdown, safe on the main thread without scheduling work on this actor.
    nonisolated func shutdownSynchronously() { processes.shutdown() }

    final class ProcessRegistry: @unchecked Sendable {
        private let lock = NSLock()
        private var closed = false
        private var connections: [Connection] = []

        func open(executable: String?, arguments: [String], idleLimit: TimeInterval) throws -> Connection {
            try lock.withLock {
                try Task.checkCancellation()
                guard !closed else { throw CancellationError() }
                connections.removeAll { !$0.hasRunningProcess }
                let client = try Connection(executable: executable, arguments: arguments, idleLimit: idleLimit)
                connections.append(client)
                return client
            }
        }

        func shutdown(terminal: Bool = true) {
            let clients = lock.withLock { () -> [Connection] in
                if terminal { closed = true }
                let clients = connections
                connections.removeAll()
                return clients
            }
            clients.forEach { $0.stopSynchronously() }
        }
    }

    nonisolated func stream(system: String, user: @escaping @Sendable () async throws -> String,
                            schema: [String: Any]?, model: String, effort: String,
                            timing: LookupTiming, timeout: TimeInterval = 45) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                // Candidate preparation and connection initialization run concurrently.
                let prepared = Task {
                    let value = try await ClaudeCode.value(within: ClaudeCode.preparationTimeout, user)
                    timing.mark("questionReady")
                    return value
                }
                defer { prepared.cancel() }
                var client: Connection?
                var threadID: String?
                var turn: Turn?
                let startGeneration = await self.currentGeneration()
                defer {
                    if let client {
                        if let threadID { client.release(threadID, turn: turn) }
                        client.releaseUser()
                    }
                }
                do {
                    let connected = try await self.connected(timing: timing)
                    client = connected
                    try Task.checkCancellation()
                    let response = try await connected.request("thread/start", params: Self.threadParameters(
                        system: system, model: model, disabledMCP: connected.mcpNames))
                    guard let thread = response["thread"] as? [String: Any], let id = thread["id"] as? String else {
                        throw ServerError.unavailable(.missingThread)
                    }
                    threadID = id
                    guard thread["ephemeral"] as? Bool == true else {
                        throw ServerError.unavailable(.nonEphemeralThread)
                    }
                    guard (response["instructionSources"] as? [String] ?? []).isEmpty else {
                        throw ServerError.unavailable(.unexpectedInstructions)
                    }
                    guard response["model"] as? String == nil || response["model"] as? String == model else {
                        throw ServerError.unavailable(.unexpectedModel)
                    }
                    timing.mark("threadReady")
                    timing.mark("serverThreadReady")
                    let message = try await ClaudeCode.value(within: ClaudeCode.preparationTimeout) { try await prepared.value }
                    try Task.checkCancellation()
                    let active = Turn(timing: timing, onSnapshot: { continuation.yield($0) })
                    turn = active
                    connected.register(id, turn: active)
                    var params: [String: Any] = ["threadId": id, "model": model, "effort": effort,
                        "input": [["type": "text", "text": message, "text_elements": []]],
                        "approvalPolicy": "never", "sandboxPolicy": ["type": "readOnly", "networkAccess": false]]
                    if let schema { params["outputSchema"] = schema }
                    timing.mark("sent")
                    timing.mark("serverSent")
                    // The caller can cancel promptly. Keep the bounded acknowledgment alive so a late turn ID
                    // can still be interrupted after this stream has released its thread.
                    let acknowledgment = Task {
                        let started = try await connected.request("turn/start", params: params)
                        if active.setID((started["turn"] as? [String: Any])?["id"] as? String) {
                            connected.release(id, turn: active)
                        }
                    }
                    _ = try await Deadline.value(within: 5, timeout: ServerError.failed(.turnStartTimeout)) {
                        try await acknowledgment.value
                    }
                    try Task.checkCancellation()
                    let final = try await Deadline.value(within: timeout, timeout: ServerError.failed(.turnTimeout)) {
                        try await active.value()
                    }
                    continuation.yield(final)
                    timing.mark("completed")
                    continuation.finish()
                } catch {
                    if error is CancellationError || Task.isCancelled { continuation.finish(throwing: CancellationError()) }
                    else if error is PreparationTimeout { continuation.finish(throwing: error) }
                    else if turn == nil {
                        let reason = Self.reason(for: error)
                        timing.record(reason: reason)
                        await self.suspendUnavailableServer(reason: reason, failed: client, generation: startGeneration)
                        continuation.finish(throwing: ServerError.unavailable(reason))
                    }
                    else {
                        timing.record(reason: Self.reason(for: error))
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func reason(for error: Error) -> LookupTiming.Reason {
        if let error = error as? ServerError {
            switch error { case .unavailable(let reason), .failed(let reason): return reason }
        }
        if error is PreparationTimeout { return .preparationTimeout }
        return .unknown
    }

    private func connected(timing: LookupTiming) async throws -> Connection {
        guard ProcessInfo.processInfo.systemUptime >= unavailableUntil else {
            timing.record(path: .serverCooldown)
            throw ServerError.unavailable(cooldownReason)
        }
        if let connection, connection.acquireUser() {
            timing.record(path: .appServerWarm)
            timing.mark("serverReused")
            return connection
        }
        timing.record(path: .appServerCold)
        if let opening {
            let started = generation
            let ready = try await opening.value
            guard generation == started else { throw CancellationError() }
            guard ready.acquireUser() else { throw ServerError.failed(.connectionClosed) }
            timing.mark("serverReady")
            return ready
        }
        let started = generation
        let task = Task { [executable, arguments, processes, idleLimit] in
            let client = try processes.open(executable: executable, arguments: arguments ?? Self.arguments, idleLimit: idleLimit)
            timing.mark("processLaunched")
            timing.mark("serverProcessLaunched")
            do {
                _ = try await client.request("initialize", params: ["clientInfo": ["name": "dict_lookup", "title": "Xdict",
                    "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"],
                    "capabilities": ["experimentalApi": true]])
                client.notify("initialized", params: [:])
                let read = try await client.request("config/read", params: ["includeLayers": true])
                // Empty TOML tables merge with user config. Explicitly disable every inherited MCP registration.
                let config = read["config"] as? [String: Any] ?? [:]
                client.mcpNames = Array((config["mcp_servers"] as? [String: Any] ?? [:]).keys)
                if let providers = config["model_providers"] as? [String: Any], providers["openai"] != nil {
                    throw ServerError.unavailable(.customProvider)
                }
                if let layers = read["layers"] as? [[String: Any]], layers.contains(where: {
                    let values = $0["config"] as? [String: Any] ?? [:]
                    return values["chatgpt_base_url"] != nil
                }) { throw ServerError.unavailable(.customRouting) }
                if let layers = read["layers"] as? [[String: Any]], layers.contains(where: {
                    ($0["config"] as? [String: Any])?["model_instructions_file"] != nil
                }) { throw ServerError.unavailable(.customInstructions) }
                timing.mark("serverReady")
                return client
            } catch { client.stop(); throw error }
        }
        // The shared opening task outlives an individual lookup's cancellation; only shutdown cancels it.
        opening = task
        do {
            let client = try await task.value
            guard generation == started else {
                client.stop()
                throw CancellationError()
            }
            connection = client
            guard client.acquireUser() else { throw ServerError.failed(.connectionClosed) }
            if opening == task { opening = nil }
            return client
        } catch {
            if opening == task { opening = nil }
            throw error
        }
    }

    private func currentGeneration() -> Int { generation }

    private static func isConnectionFailure(_ reason: LookupTiming.Reason) -> Bool {
        switch reason {
        case .connectionClosed, .initializeTimeout, .configTimeout, .threadTimeout, .requestTimeout:
            return true
        default:
            return false
        }
    }

    private func suspendUnavailableServer(reason: LookupTiming.Reason, failed: Connection? = nil, generation started: Int) {
        guard generation == started else { return }
        if let failed, Self.isConnectionFailure(reason) {
            if connection === failed { connection = nil }
            failed.retire()
            retiredConnections = retiredConnections.filter { $0.value.isAlive }
            if failed.isAlive { retiredConnections[ObjectIdentifier(failed)] = failed }
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now >= unavailableUntil { unavailableUntil = now + 60; cooldownReason = reason }
    }

    func shutdown() {
        generation += 1
        connection?.stop()
        connection = nil
        retiredConnections.values.forEach { $0.stop() }
        retiredConnections.removeAll()
        opening?.cancel()
        opening = nil
        processes.shutdown(terminal: false)
        unavailableUntil = 0
    }

    static var arguments: [String] {
        // Reuse the tool/context restrictions, excluding exec-only flags and per-request instructions/model.
        let exec = Codex.arguments(system: "", model: Codex.preferredModel, schema: nil)
        var result = ["app-server", "--stdio", "-c", "notify=[]", "-c", "developer_instructions=\"\"", "-c", "model_provider=\"openai\""]
        var i = 0
        while i < exec.count {
            if exec[i] == "--disable", i + 1 < exec.count { result += [exec[i], exec[i + 1]]; i += 2; continue }
            if exec[i] == "-c", i + 1 < exec.count {
                let value = exec[i + 1]
                if !value.hasPrefix("instructions="), !value.hasPrefix("model_reasoning_effort=") { result += ["-c", value] }
                i += 2; continue
            }
            i += 1
        }
        return result
    }

    static func threadParameters(system: String, model: String, disabledMCP: [String]) -> [String: Any] {
        ["model": model, "modelProvider": "openai", "baseInstructions": system, "developerInstructions": "",
         "ephemeral": true, "approvalPolicy": "never", "sandbox": "read-only", "allowProviderModelFallback": false,
         "cwd": FileManager.default.temporaryDirectory.path,
         "config": ["mcp_servers": Dictionary(uniqueKeysWithValues: disabledMCP.map { ($0, ["enabled": false]) }),
                    "developer_instructions": ""]]
    }

    final class Turn: @unchecked Sendable {
        private let lock = NSLock()
        private var identifier: String?
        private var messages: [String: String] = [:]
        private var ignored = Set<String>()
        private var finalMessageID: String?
        private var released = false
        private var last = ""
        private var ended = false
        private let completion = Deadline.OneShot<String>()
        private let onSnapshot: (String) -> Void
        private let timing: LookupTiming
        init(timing: LookupTiming, onSnapshot: @escaping (String) -> Void) { self.timing = timing; self.onSnapshot = onSnapshot }
        var id: String? { lock.withLock { identifier } }
        /// True if a late acknowledgment acquired the ID after its lookup had already released the turn.
        @discardableResult func setID(_ id: String?) -> Bool {
            lock.withLock { if identifier == nil { identifier = id }; return released && identifier != nil }
        }
        func releaseID() -> String? { lock.withLock { released = true; return identifier } }
        func value() async throws -> String { try await withCheckedThrowingContinuation { completion.attach($0) } }
        func fail(_ error: Error) { lock.withLock { ended = true }; completion.resume(.failure(error)) }

        func receive(_ method: String, _ params: [String: Any]) {
            var snapshot: String?
            var result: Result<String, Error>?
            lock.withLock {
                guard !ended else { return }
                if let eventID = params["turnId"] as? String, let identifier, eventID != identifier { return }
                if method == "turn/started", let turn = params["turn"] as? [String: Any] { identifier = turn["id"] as? String }
                if method == "model/rerouted" { result = .failure(ServerError.failed(.modelRerouted)) }
                if method == "item/started" || method == "item/completed", let item = params["item"] as? [String: Any],
                   item["type"] as? String == "agentMessage", let id = item["id"] as? String {
                    if let phase = item["phase"] as? String {
                        if phase == "final_answer" {
                            if method == "item/started" || finalMessageID == nil {
                                finalMessageID = id
                                last = messages[id] ?? ""
                            }
                        }
                        else { ignored.insert(id) }
                    }
                    if method == "item/completed", !ignored.contains(id), finalMessageID == nil || finalMessageID == id,
                       let text = item["text"] as? String {
                        messages[id] = text; last = text; snapshot = text
                    }
                }
                if method == "item/agentMessage/delta", let id = params["itemId"] as? String, !ignored.contains(id),
                   finalMessageID == nil || finalMessageID == id, let delta = params["delta"] as? String {
                    messages[id, default: ""] += delta
                    last = messages[id]!
                    snapshot = last
                }
                if method == "turn/completed", let turn = params["turn"] as? [String: Any] {
                    if turn["status"] as? String == "completed", !last.isEmpty { result = .success(last) }
                    else {
                        result = .failure(ServerError.failed(turn["status"] as? String == "completed" ? .emptyResult : .turnFailed))
                    }
                }
                if result != nil { ended = true }
            }
            if let snapshot { timing.mark("firstOutput"); onSnapshot(snapshot) }
            if let result { completion.resume(result) }
        }
    }

    final class Connection: @unchecked Sendable {
        private let child = ClaudeCode.Child()
        private let lock = NSLock()
        private var sequence = 0
        private var dead = false
        private var retired = false
        private var users = 0
        private let idleLimit: TimeInterval
        private var idle: DispatchWorkItem?
        private var idleToken = UUID()
        private let terminationLock = NSLock()
        private struct Pending {
            let once: Deadline.OneShot<[String: Any]>
            let rejection: LookupTiming.Reason
            func resume(_ result: Result<[String: Any], Error>) { once.resume(result) }
        }
        private var pending: [Int: Pending] = [:]
        private var turns: [String: Turn] = [:]
        private var reader: Task<Void, Never>?
        private var errors: ClaudeCode.ErrorOutput?
        private let input: PipeWriter
        var mcpNames: [String] = []

        init(executable: String?, arguments: [String], idleLimit: TimeInterval = 600) throws {
            self.idleLimit = idleLimit
            guard let executable else { throw ServerError.unavailable(.executableMissing) }
            let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
            input = PipeWriter(stdin.fileHandleForWriting)
            let process = child.process
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.currentDirectoryURL = FileManager.default.temporaryDirectory
            process.environment = Codex.environment
            process.standardInput = stdin; process.standardOutput = stdout; process.standardError = stderr
            do { _ = try child.start() } catch { throw ServerError.unavailable(.launchFailed) }
            errors = ClaudeCode.ErrorOutput(stderr.fileHandleForReading)
            reader = Task { [weak self] in
                for await line in ClaudeCode.lines(of: stdout.fileHandleForReading) { self?.receive(line) }
                self?.stop()
            }
        }

        deinit { input.close(); child.cancel(); errors?.stop(); reader?.cancel() }

        /// Includes a stopped connection still waiting for TERM escalation.
        var hasRunningProcess: Bool { child.process.isRunning }
        /// Whether this connection can still service existing requests/turns.
        var isAlive: Bool { lock.withLock { !dead } && child.process.isRunning }
        /// Whether new lookups may reuse this connection.
        var canReuse: Bool { lock.withLock { !dead && !retired } && child.process.isRunning }
        @discardableResult
        func acquireUser() -> Bool {
            lock.withLock {
                guard !dead && !retired else { return false }
                idle?.cancel(); idle = nil; idleToken = UUID()
                users += 1
                return true
            }
        }
        func releaseUser() {
            let shouldStop = lock.withLock { () -> Bool in
                users = max(0, users - 1)
                return scheduleIdleLocked()
            }
            if shouldStop { stop() }
        }
        func register(_ thread: String, turn: Turn) {
            lock.withLock {
                idle?.cancel(); idle = nil; idleToken = UUID()
                turns[thread] = turn
            }
        }

        /// Called under lock. Retirement stops immediately; warm connections get a fresh idle period.
        private func scheduleIdleLocked() -> Bool {
            guard !dead, users == 0, turns.isEmpty, pending.isEmpty else { return false }
            if retired { return true }
            idle?.cancel()
            let token = UUID()
            idleToken = token
            let work = DispatchWorkItem { [weak self] in self?.expireIdle(token) }
            idle = work
            DispatchQueue.global().asyncAfter(deadline: .now() + max(0, idleLimit), execute: work)
            return false
        }

        private func expireIdle(_ token: UUID) {
            let shouldStop = lock.withLock { () -> Bool in
                guard token == idleToken, !dead, users == 0, turns.isEmpty, pending.isEmpty else { return false }
                // Claim retirement atomically so a new lookup cannot acquire between this check and stop().
                retired = true
                return true
            }
            if shouldStop { stop() }
        }

        private static func timeoutReason(_ method: String) -> LookupTiming.Reason {
            switch method {
            case "initialize": return .initializeTimeout
            case "config/read": return .configTimeout
            case "thread/start": return .threadTimeout
            case "turn/start": return .turnStartTimeout
            default: return .requestTimeout
            }
        }
        private static func rejectionReason(_ method: String) -> LookupTiming.Reason {
            switch method {
            case "initialize": return .initializeRejected
            case "config/read": return .configRejected
            case "thread/start": return .threadRejected
            default: return .rpcRejected
            }
        }

        func request(_ method: String, params: [String: Any], timeout: TimeInterval = 5) async throws -> [String: Any] {
            let once = Deadline.OneShot<[String: Any]>()
            let id = lock.withLock { () -> Int in sequence += 1; pending[sequence] = Pending(once: once, rejection: Self.rejectionReason(method)); return sequence }
            // A request given up on (timeout, cancellation) is failed as it goes: once unregistered, no reply could
            // ever resume the task still waiting on it.
            defer {
                let shouldStop = lock.withLock { () -> Bool in
                    pending.removeValue(forKey: id)
                    return scheduleIdleLocked()
                }
                if shouldStop { stop() }
                once.resume(.failure(ServerError.failed(.connectionClosed)))
            }
            guard isAlive else { throw ServerError.failed(.connectionClosed) }
            try send(["id": id, "method": method, "params": params])
            return try await Deadline.value(within: timeout, timeout: ServerError.failed(Self.timeoutReason(method))) {
                try await withCheckedThrowingContinuation { once.attach($0) }
            }
        }

        func notify(_ method: String, params: [String: Any]) { try? send(["method": method, "params": params]) }
        private func fire(_ method: String, params: [String: Any]) {
            let id = lock.withLock { () -> Int in sequence += 1; return sequence }
            try? send(["id": id, "method": method, "params": params])
        }

        func release(_ thread: String, turn: Turn?) {
            if let id = turn?.releaseID() { fire("turn/interrupt", params: ["threadId": thread, "turnId": id]) }
            fire("thread/unsubscribe", params: ["threadId": thread])
            let shouldStop = lock.withLock { () -> Bool in
                turns.removeValue(forKey: thread)
                return scheduleIdleLocked()
            }
            // Its events no longer arrive; a wait the lookup gave up on ends instead of lasting forever.
            turn?.fail(ServerError.failed(.connectionClosed))
            if shouldStop { stop() }
        }

        /// Stops reusing this connection for new requests without aborting unrelated active lookups; once all active
        /// users and turns finish, the underlying process is stopped.
        func retire() {
            let shouldStop = lock.withLock { () -> Bool in
                retired = true
                return scheduleIdleLocked()
            }
            if shouldStop { stop() }
        }

        private func send(_ object: [String: Any]) throws {
            var data = try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
            data.append(10)
            input.send(data, failed: { [weak self] in self?.stop() })
        }

        private func receive(_ line: String) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return }
            if let method = object["method"] as? String {
                // Dict never executes requests originating from the model, including approvals and auth changes.
                if let id = object["id"] {
                    try? send(["id": id, "error": ["code": -32601, "message": "Tools are unavailable in Dict lookups"]])
                    return
                }
                let params = object["params"] as? [String: Any] ?? [:]
                if let thread = params["threadId"] as? String { lock.withLock { turns[thread] }?.receive(method, params) }
            } else if let id = object["id"] as? Int, let waiting = lock.withLock({ pending[id] }) {
                if object["error"] != nil {
                    waiting.resume(.failure(ServerError.failed(waiting.rejection)))
                } else { waiting.resume(.success(object["result"] as? [String: Any] ?? [:])) }
            }
        }

        /// Does not depend on a Task or the main run loop surviving application termination.
        func stopSynchronously(grace: TimeInterval = 0.25) {
            terminationLock.withLock {
                stop()
                let process = child.process
                let deadline = ProcessInfo.processInfo.systemUptime + max(0, grace)
                while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
                    Thread.sleep(forTimeInterval: 0.005)
                }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                process.waitUntilExit()
            }
        }

        func stop() {
            let all = lock.withLock { () -> ([Pending], [Turn]) in
                dead = true
                idle?.cancel(); idle = nil; idleToken = UUID()
                let all = (Array(pending.values), Array(turns.values))
                pending.removeAll(); turns.removeAll()
                return all
            }
            let error = ServerError.failed(.connectionClosed)
            all.0.forEach { $0.resume(.failure(error)) }; all.1.forEach { $0.fail(error) }
            input.close(); child.cancel(); errors?.stop(); reader?.cancel()
        }
    }
}
