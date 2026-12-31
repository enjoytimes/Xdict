import Foundation

/// The Mac's engines: Claude Code and Codex (subscriptions), the Anthropic API through the `ant` login, and Ollama.
extension ModelTransports {
    // Read as a default argument, outside the main actor: nothing in it may need the main actor.
    static let live: ModelTransports = {
        var transports = configured(codexModel: Codex.model(in: AppDefaults.store), codexEffort: Codex.effort)
        transports.snapshot = { configured(codexModel: Codex.model(in: AppDefaults.store), codexEffort: Codex.effort) }
        return transports
    }()

    private static func configured(codexModel: String, codexEffort: String) -> ModelTransports {
        let effort = Codex.supportedEffort(codexEffort, for: codexModel)
        return ModelTransports(
        isAvailable: { engine in
            switch engine {
            case .claudeCode: return ClaudeCode.executablePath != nil
            case .codex: return Codex.executablePath != nil
            case .claudeAPI: return Claude.isConfigured
            case .local: return true
            default: return false
            }
        },
        displayName: { engine in
            switch engine {
            case .claudeCode: return ClaudeCode.displayName
            case .codex: return "\(Codex.name(for: codexModel))（Codex）"
            case .claudeAPI: return Claude.displayName
            default: return engine.title
            }
        },
        stream: { engine, system, user in
            switch engine {
            case .claudeCode: return ClaudeCode.stream(system: system, user: user)
            case .codex: return Codex.stream(system: system, user: user, model: codexModel, effort: effort)
            default: return Claude.stream(system: system, user: user)
            }
        },
        structured: { engine, system, user, schema in
            if engine == .claudeCode { return try await ClaudeCode.structured(system: system, user: user, schema: schema) }
            if engine == .codex { return try await Codex.structured(system: system, user: user, schema: schema, model: codexModel, effort: effort) }
            var text = ""
            for try await chunk in Claude.stream(system: system, user: try await user(), schema: schema) { text += chunk }
            return try Explainer.jsonObject(text)
        },
        local: { model, system, user, format in Ollama.chat(model: model, system: system, user: user, format: format) },
        isOffline: { try await Connectivity.isOffline() },
        offlineLocal: { model, system, user, format in
            Ollama.chat(model: model, system: system, user: user, format: format, strictlyLocal: true)
        },
        structuredStream: { engine, system, user, schema in
            guard engine == .codex else { return nil }
            return Codex.snapshots(system: system, user: user, schema: schema, model: codexModel, effort: effort)
        }) }
}
