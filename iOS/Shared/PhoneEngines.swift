import Foundation
import FoundationModels

/// The iPhone's engines: the reader's own API keys for Anthropic, OpenAI, xAI and DeepSeek, and Apple's on-device
/// model as the local fallback (offline, or when the chosen provider fails before answering).
enum PhoneEngines {
    struct Provider {
        let engine: Explainer.Engine
        let key: KeyStore.Key
        let defaultModel: String
        /// OpenAI-compatible chat completions endpoint; nil for Anthropic's Messages API.
        let chatCompletions: URL?
    }

    static let providers: [Provider] = [
        Provider(engine: .anthropic, key: .anthropic, defaultModel: "claude-sonnet-5-5", chatCompletions: nil),
        Provider(engine: .openAI, key: .openAI, defaultModel: "gpt-5", chatCompletions: URL(string: "https://api.openai.com/v1/chat/completions")),
        Provider(engine: .xAI, key: .xAI, defaultModel: "grok-4", chatCompletions: URL(string: "https://api.x.ai/v1/chat/completions")),
        Provider(engine: .deepSeek, key: .deepSeek, defaultModel: "deepseek-chat", chatCompletions: URL(string: "https://api.deepseek.com/chat/completions")),
    ]

    static func provider(_ engine: Explainer.Engine) -> Provider? { providers.first { $0.engine == engine } }

    /// The model the reader chose for a provider, or its default.
    static func model(_ provider: Provider) -> String {
        let stored = AppDefaults.store.string(forKey: "model.\(provider.engine.rawValue)")?.trimmingCharacters(in: .whitespaces) ?? ""
        return stored.isEmpty ? provider.defaultModel : stored
    }

    @MainActor
    static func setModel(_ name: String, for provider: Provider) {
        AppDefaults.store.set(name.trimmingCharacters(in: .whitespaces), forKey: "model.\(provider.engine.rawValue)")
        PhoneSetup.settingsDidSave()
    }

    static var localModelAvailable: Bool {
        // Availability probing itself must not initialize the system model inside the share extension.
        guard PhoneSetup.runtime != .actionExtension else { return false }
        return SystemLanguageModel.default.isAvailable
    }

    /// The on-device model has a small context (4096 tokens, the answer included): the grounding text is cut to
    /// fit, and cut again by half if the model still finds it too long.
    static let localInputLimit = 3000

    enum EngineError: LocalizedError {
        case noKey(String), http(Int, String), unreadable, localUnavailable

        var errorDescription: String? {
            switch self {
            case let .noKey(name): return "没有填写 \(name) 的 API Key"
            case let .http(code, body): return "HTTP \(code)" + (body.isEmpty ? "" : "：\(body.prefix(160))")
            case .unreadable: return "回复无法解析"
            case .localUnavailable: return "本机模型不可用（需要开启 Apple 智能），且没有网络或 API Key"
            }
        }
    }

    // MARK: - Remote providers

    static func stream(_ engine: Explainer.Engine, system: String, user: String, json: Bool = false, model: String? = nil) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            if engine == .local, PhoneSetup.runtime == .actionExtension {
                continuation.finish(throwing: PhoneLookupServiceError.localUnavailableInExtension)
                return
            }
            let task = Task {
                do {
                    guard let provider = provider(engine) else { throw EngineError.unreadable }
                    guard let key = KeyStore.get(provider.key) else { throw EngineError.noKey(engine.title) }
                    let request = try self.request(provider, key: key, system: system, user: user, json: json,
                                                   model: model ?? self.model(provider))
                    let (bytes, response) = try await URLSession.shared.bytes(for: request)
                    if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                        var data = Data()
                        for try await byte in bytes {
                            try Task.checkCancellation()
                            data.append(byte)
                            if data.count >= 1024 { break }
                        }
                        throw EngineError.http(http.statusCode, String(decoding: data, as: UTF8.self))
                    }
                    // Complete only when the provider says so: a dropped connection is an error, not a short answer.
                    var parser = StreamParser(kind: provider.chatCompletions == nil ? .anthropic : .chatCompletions)
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        if let text = try parser.feed(line) { continuation.yield(text) }
                        if parser.isComplete { break }
                    }
                    try parser.finish()
                    continuation.finish()
                } catch let error as URLError where error.code == .cancelled {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func request(_ provider: Provider, key: String, system: String, user: String, json: Bool,
                                model: String) throws -> URLRequest {
        var request: URLRequest
        var body: [String: Any]
        if let url = provider.chatCompletions {
            request = URLRequest(url: url)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            body = ["model": model, "stream": true,
                    "messages": [["role": "system", "content": system], ["role": "user", "content": user]]]
            if json { body["response_format"] = ["type": "json_object"] }
        } else {
            request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            body = ["model": model, "max_tokens": 1500, "stream": true, "system": system,
                    "messages": [["role": "user", "content": user]]]
        }
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// One JSON object, asked for in words (not every provider takes a JSON schema) and parsed.
    static func structured(_ engine: Explainer.Engine, system: String, user: String, schema: [String: Any],
                           model: String? = nil) async throws -> [String: Any] {
        var text = ""
        for try await chunk in stream(engine, system: system + "\n" + Prompts.jsonInstruction(schema: schema), user: user,
                                      json: true, model: model) {
            text += chunk
        }
        return try Explainer.jsonObject(jsonBody(text))
    }

    /// The object inside a reply that wrapped it in a code fence or prose.
    static func jsonBody(_ text: String) -> String {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end else { return text }
        return String(text[start...end])
    }

    /// The chat models the provider offers this key, from its `/models` list.
    static func models(_ provider: Provider) async throws -> [String] {
        guard let key = KeyStore.get(provider.key) else { throw EngineError.noKey(provider.engine.title) }
        var request: URLRequest
        if let chat = provider.chatCompletions {
            // …/v1/chat/completions → …/v1/models
            request = URLRequest(url: chat.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("models"))
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        } else {
            request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models?limit=100")!)
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        }
        request.timeoutInterval = 20
        let (data, response) = try await URLSession.shared.data(for: request)
        do {
            return try ProviderModels.chatModels(from: data)
        } catch StreamParser.Failure.unreadable {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { throw EngineError.http(code, String(decoding: data.prefix(300), as: UTF8.self)) }
            throw StreamParser.Failure.unreadable
        }
    }

    // MARK: - The on-device model

    /// The whole answer at once: a streamed snapshot can revise what came before, which text already passed on
    /// can't take back. Asked for an object, the model is given its schema, as the remote engines are.
    static func local(system: String, user: String, schema: [String: Any]?) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            guard PhoneSetup.runtime != .actionExtension else {
                continuation.finish(throwing: PhoneLookupServiceError.localUnavailableInExtension)
                return
            }
            let task = Task {
                do {
                    guard localModelAvailable else { throw EngineError.localUnavailable }
                    let instructions = system + (schema.map { "\n" + Prompts.jsonInstruction(schema: $0) } ?? "")
                    func answer(within limit: Int) async throws -> String {
                        try await LanguageModelSession(instructions: instructions).respond(to: Prompts.fitted(user, limit: limit)).content
                    }
                    let text: String
                    do {
                        text = try await answer(within: localInputLimit)
                    } catch LanguageModelSession.GenerationError.exceededContextWindowSize {
                        text = try await answer(within: localInputLimit / 2)
                    }
                    try Task.checkCancellation()
                    continuation.yield(schema != nil ? Self.jsonBody(text) : text)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

extension ModelTransports {
    /// Read each time: the keys and the chosen models can change in 设置 while the app runs.
    static var live: ModelTransports {
        ModelTransports(
            isAvailable: { engine in
                if engine == .local { return PhoneEngines.localModelAvailable }
                guard let provider = PhoneEngines.provider(engine) else { return false }
                return KeyStore.get(provider.key) != nil
            },
            displayName: { engine in
                guard let provider = PhoneEngines.provider(engine) else { return engine.title }
                return "\(PhoneEngines.model(provider))（\(engine.title)）"
            },
            localName: { _ in "Apple 本机模型" },
            stream: { engine, system, user in PhoneEngines.stream(engine, system: system, user: user) },
            structured: { engine, system, user, schema in
                try await PhoneEngines.structured(engine, system: system, user: try await user(), schema: schema)
            },
            local: { _, system, user, format in PhoneEngines.local(system: system, user: user, schema: format) })
    }
}
