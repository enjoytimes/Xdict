import Foundation

/// Minimal streaming client for a local Ollama server.
enum Ollama {
    private static let defaultURL = URL(string: "http://localhost:11434")!

    static var baseURL: URL {
        UserDefaults.standard.string(forKey: "ollamaURL").flatMap(URL.init(string:)) ?? defaultURL
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let localSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()

    /// Normal mode keeps the user's proxy, credentials and redirect behavior for configured servers.
    /// Strict mode must use the same isolated transport for model verification and generation.
    static func session(strictlyLocal: Bool) -> URLSession {
        strictlyLocal ? localSession : .shared
    }

    static func models() async -> [String] {
        localModels((try? await tags(at: baseURL, session: session(strictlyLocal: false))) ?? [])
    }

    /// Pin localhost to a numeric loopback address; do not resolve arbitrary DNS names or accept credentials,
    /// query strings or fragments that could change how a proxy/server interprets this destination.
    static func loopbackURL(_ url: URL) throws -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              let host = parts.host?.lowercased(),
              ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host) else {
            throw localFailure("离线模式只允许本机 Ollama 地址（localhost、127.0.0.1 或 ::1）")
        }
        if host == "localhost" { parts.host = "127.0.0.1" }
        guard let result = parts.url else { throw localFailure("Ollama 本机地址无效") }
        return result
    }

    private static func localFailure(_ message: String) -> NSError {
        NSError(domain: "Ollama", code: -3, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// An exact installed tag (or its implicit :latest alias), with no cloud metadata, is required.
    static func verifiedLocalModel(_ model: String, in list: [[String: Any]]) -> Bool {
        let tag = model.contains(":") ? model : model + ":latest"
        let matches = list.filter {
            guard let name = $0["name"] as? String else { return false }
            return name == model || name == tag
        }
        return !matches.isEmpty && matches.allSatisfy { $0["remote_host"] == nil && $0["remote_model"] == nil }
    }

    /// Both modes require a successful model list before sending text. Strict transport also refuses redirects.
    private static func tags(at url: URL, session: URLSession) async throws -> [[String: Any]] {
        var request = URLRequest(url: url.appendingPathComponent("api/tags"))
        request.timeoutInterval = 5
        do {
            let (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
            return try verifiedTags(data, response: response)
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            throw localFailure("无法读取 Ollama 模型列表，无法验证模型是否在本机运行。请检查 Ollama 服务及 /api/tags。")
        }
    }

    /// Reject invalid responses without exposing server bodies or credentials in an error message.
    static func verifiedTags(_ data: Data, response: URLResponse) throws -> [[String: Any]] {
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = obj["models"] as? [[String: Any]] else {
            throw localFailure("无法读取 Ollama 模型列表，无法验证模型是否在本机运行。请检查 Ollama 服务及 /api/tags。")
        }
        return models
    }

    /// A model chosen before cloud models were left out of 设置 would still send the sentence to ollama.com.
    static func runsInCloud(_ model: String, in list: [[String: Any]]) -> Bool {
        list.contains { $0["name"] as? String == model && ($0["remote_host"] != nil || $0["remote_model"] != nil) }
    }

    /// The models that run on this Mac. Ollama also lists cloud models (with a `remote_host`) and forwards their
    /// requests to ollama.com; offered as the local model, they would send the reader's sentences there unannounced.
    static func localModels(_ list: [[String: Any]]) -> [String] {
        list.compactMap { $0["remote_host"] == nil && $0["remote_model"] == nil ? $0["name"] as? String : nil }
    }

    /// Streams the assistant's reply chunk by chunk.
    /// - Parameter format: a JSON schema the reply must follow; selection requests also use temperature 0.
    static func chat(model: String, system: String, user: String, format: [String: Any]? = nil,
                     strictlyLocal: Bool = false) -> AsyncThrowingStream<String, Error> {
        // Freeze the endpoint for both validation and generation, even if settings change while awaiting tags.
        let endpoint = baseURL
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try Task.checkCancellation()
                    let endpoint = strictlyLocal ? try loopbackURL(endpoint) : endpoint
                    let session = session(strictlyLocal: strictlyLocal)
                    let list = try await tags(at: endpoint, session: session)
                    try Task.checkCancellation()
                    if strictlyLocal && !verifiedLocalModel(model, in: list) {
                        throw localFailure("Ollama 模型未安装或不能确认在本机运行，请在设置里选择已安装的本机模型")
                    }
                    if runsInCloud(model, in: list) {
                        throw NSError(domain: "Ollama", code: 0, userInfo: [NSLocalizedDescriptionKey:
                            "Ollama 模型 \(model) 在云端运行，句子会发到 ollama.com：请在设置里换一个本机模型"])
                    }
                    var req = URLRequest(url: endpoint.appendingPathComponent("api/chat"))
                    req.httpMethod = "POST"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.timeoutInterval = 120
                    var body: [String: Any] = [
                        "model": model,
                        "stream": true,
                        "think": false,
                        // Ollama unloads idle models after 5 minutes; reloading adds seconds to the next lookup.
                        "keep_alive": "30m",
                        "options": ["temperature": format == nil ? 0.2 : 0],
                        "messages": [
                            ["role": "system", "content": system],
                            ["role": "user", "content": user],
                        ],
                    ]
                    if let format { body["format"] = format }
                    req.httpBody = try JSONSerialization.data(withJSONObject: body)

                    let (bytes, response) = try await session.bytes(for: req)
                    if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                        var text = ""
                        for try await line in bytes.lines { text += line }
                        throw NSError(domain: "Ollama", code: http.statusCode,
                                      userInfo: [NSLocalizedDescriptionKey: "Ollama \(http.statusCode): \(text)"])
                    }
                    var done = false
                    for try await line in bytes.lines {
                        let chunk = try read(line)
                        if let text = chunk.text { continuation.yield(text) }
                        if chunk.done { done = true; break }
                    }
                    if !done {
                        throw NSError(domain: "Ollama", code: -2, userInfo: [NSLocalizedDescriptionKey: "Ollama 的回复中途断开"])
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// What one line of the streamed reply adds, and whether it ends the reply. A line that can't be read, or an
    /// end at the length limit, throws: a reply missing a piece is never passed off as complete.
    static func read(_ line: String) throws -> (text: String?, done: Bool) {
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return (nil, false) }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
            throw StreamParser.Failure.unreadable
        }
        if let err = obj["error"] as? String {
            throw NSError(domain: "Ollama", code: -1, userInfo: [NSLocalizedDescriptionKey: err])
        }
        let done = obj["done"] as? Bool == true
        if done, obj["done_reason"] as? String == "length" { throw StreamParser.Failure.length }
        let content = (obj["message"] as? [String: Any])?["content"] as? String
        return (content?.isEmpty == false ? content : nil, done)
    }
}
