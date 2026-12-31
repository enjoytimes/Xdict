import Foundation

/// Streams explanations from Claude through the Anthropic API.
///
/// Authentication is the Anthropic CLI's OAuth login on a dedicated `dict` profile
/// (`ant --profile dict auth login`), so Dict never stores a key itself and doesn't touch
/// whichever profile Claude Code or other tools use. Usage is billed to the Anthropic API
/// organization chosen at login, separately from a Claude subscription.
enum Claude {
    static let model = "claude-sonnet-5-5"
    static let displayName = "Claude Sonnet 5.5"
    static let profile = "dict"

    enum ClaudeError: LocalizedError {
        case antNotFound, notLoggedIn(String), http(Int, String), refusal(String?), incomplete(String)

        var errorDescription: String? {
            switch self {
            case .antNotFound: return "没有找到 ant（Anthropic CLI）。请先安装：brew install anthropics/tap/ant"
            case let .notLoggedIn(detail): return "Claude 未登录，请在终端运行 ant --profile \(profile) auth login（\(detail)）"
            case let .http(code, body): return "Claude API 返回 HTTP \(code)：\(body)"
            case let .refusal(category): return "Claude 拒绝了这个请求\(category.map { "（\($0)）" } ?? "")"
            case let .incomplete(reason): return "Claude 的回复不完整（\(reason)）"
            }
        }
    }

    static var antPath: String? {
        ["/opt/homebrew/bin/ant", "/usr/local/bin/ant", NSHomeDirectory() + "/go/bin/ant"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Whether the user has logged in; checked without a network call.
    static var isConfigured: Bool {
        antPath != nil && FileManager.default.fileExists(atPath: NSHomeDirectory() + "/.config/anthropic/credentials/\(profile).json")
    }

    // MARK: - Token

    private static let tokenCache = TokenCache()

    /// `print-credentials` refreshes the OAuth token when it is near expiry, so a short cache is enough.
    actor TokenCache {
        private var token: String?
        private var fetchedAt = Date.distantPast
        private var inFlight: Task<String, Error>?

        func get(forceRefresh: Bool) async throws -> String {
            if !forceRefresh, let token, Date().timeIntervalSince(fetchedAt) < 120 { return token }
            if let running = inFlight { return try await running.value }
            let task = Task { try await Claude.fetchToken() }
            inFlight = task
            defer { if inFlight == task { inFlight = nil } }
            let fresh = try await task.value
            token = fresh
            fetchedAt = Date()
            return fresh
        }
    }

    /// - Parameters:
    ///   - executable: the `ant` to run (tests pass a stand-in).
    ///   - timeout: how long the refresh may take before it is stopped.
    static func fetchToken(executable: String? = antPath, timeout: TimeInterval = 15) async throws -> String {
        guard let ant = executable else { throw ClaudeError.antNotFound }
        // Raced, not only stopped: a refresh that ignores SIGTERM, or a child of it holding the output open, would
        // otherwise keep the lookup from ever falling back.
        return try await Deadline.value(within: timeout + ClaudeCode.killGrace + 1,
                                        timeout: ClaudeError.notLoggedIn("刷新登录超时")) {
            let child = ClaudeCode.Child()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let process = child.process
                    process.executableURL = URL(fileURLWithPath: ant)
                    process.arguments = ["--profile", profile, "auth", "print-credentials", "--access-token"]
                    // An exported API key would not change what print-credentials prints, but keep the child environment minimal.
                    process.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin"]
                    let out = Pipe(), err = Pipe()
                    process.standardOutput = out
                    process.standardError = err
                    process.terminationHandler = { p in
                        let token = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        if p.terminationStatus == 0, !token.isEmpty, !token.contains(" ") {
                            continuation.resume(returning: token)
                        } else {
                            let detail = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                            continuation.resume(throwing: ClaudeError.notLoggedIn(String(detail.prefix(160))))
                        }
                    }
                    do {
                        guard try child.start() else {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        // A stuck token refresh ends in the failure branch above instead of hanging the lookup.
                        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { child.cancel() }
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            } onCancel: {
                child.cancel()
            }
        }
    }

    // MARK: - Messages API

    /// Streams the text of one reply. Retries once with a fresh token on 401.
    static func stream(system: String, user: String, schema: [String: Any]? = nil) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var token = try await tokenCache.get(forceRefresh: false)
                    var attempt = 0
                    while true {
                        attempt += 1
                        let (bytes, response) = try await URLSession.shared.bytes(for: request(token: token, system: system, user: user, schema: schema))
                        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                        if status == 401 && attempt == 1 {
                            token = try await tokenCache.get(forceRefresh: true)
                            continue
                        }
                        if status != 200 {
                            var body = ""
                            for try await line in bytes.lines { body += line }
                            throw ClaudeError.http(status, errorMessage(body))
                        }
                        try await readEvents(bytes.lines, into: continuation)
                        break
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func request(token: String, system: String, user: String, schema: [String: Any]? = nil) throws -> URLRequest {
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        // OAuth tokens need oauth-2025-04-20; server-side fallback reroutes certain refusals to another model.
        req.setValue("oauth-2025-04-20,server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
        let body: [String: Any] = [
            "model": model,
            "max_tokens": 4096,
            "stream": true,
            // A dictionary entry is short and latency-sensitive: adaptive thinking at low effort
            // mostly skips thinking on requests this simple.
            "thinking": ["type": "adaptive"],
            "output_config": schema.map { ["effort": "low", "format": ["type": "json_schema", "schema": $0]] } ?? ["effort": "low"],
            "fallbacks": "default",
            "system": system,
            "messages": [["role": "user", "content": user]],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return req
    }

    /// Parses the SSE stream: text deltas are yielded; a refusal, an error event, a `max_tokens` cutoff, or a
    /// stream that ends without `message_stop` throws, so a cut-off answer is never presented as complete.
    static func readEvents<S: AsyncSequence>(_ lines: S, into continuation: AsyncThrowingStream<String, Error>.Continuation) async throws
    where S.Element == String {
        var stopped = false
        for try await line in lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let data = payload.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = event["type"] as? String else { continue }
            switch type {
            case "content_block_delta":
                if let delta = event["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                   let text = delta["text"] as? String {
                    continuation.yield(text)
                }
            case "message_delta":
                let delta = event["delta"] as? [String: Any]
                switch delta?["stop_reason"] as? String {
                case "refusal":
                    let details = delta?["stop_details"] as? [String: Any]
                    throw ClaudeError.refusal(details?["category"] as? String)
                case "max_tokens":
                    throw ClaudeError.incomplete("达到长度上限")
                default:
                    break
                }
            case "message_stop":
                stopped = true
            case "error":
                let message = (event["error"] as? [String: Any])?["message"] as? String ?? payload
                throw ClaudeError.http(0, message)
            default:
                break
            }
        }
        if !stopped { throw ClaudeError.incomplete("连接中断") }
    }

    private static func errorMessage(_ body: String) -> String {
        if let data = body.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let message = (obj["error"] as? [String: Any])?["message"] as? String {
            return message
        }
        return String(body.prefix(200))
    }
}
