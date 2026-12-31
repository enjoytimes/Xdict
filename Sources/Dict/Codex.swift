import Foundation

/// Uses a private Codex app-server for streamed subscription answers; isolated exec remains the compatibility
/// path. The CLI owns login, and every request has fresh instructions and an ephemeral conversation.
enum Codex {
    static let modelKey = "codexModel"
    static let effortKey = "codexEffort"
    static let defaultEffort = "low"
    static var effort: String { AppDefaults.store.string(forKey: effortKey) == "medium" ? "medium" : defaultEffort }

    private final class ModelsCacheStore: @unchecked Sendable {
        static let shared = ModelsCacheStore()
        private let lock = NSLock()
        private var cachedMTime: Date?
        private var cachedData: Data?

        func data(at url: URL) -> Data? {
            let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            lock.lock()
            if let mtime, mtime == cachedMTime, let cachedData {
                lock.unlock()
                return cachedData
            }
            lock.unlock()
            let fresh = try? Data(contentsOf: url)
            lock.lock()
            cachedMTime = mtime
            cachedData = fresh
            lock.unlock()
            return fresh
        }
    }

    static func supportedEffort(_ requested: String, for model: String, cache: Data? = ModelsCacheStore.shared.data(at: modelsCache)) -> String {
        guard let cache, let object = try? JSONSerialization.jsonObject(with: cache) as? [String: Any],
              let models = object["models"] as? [[String: Any]],
              let entry = models.first(where: { $0["slug"] as? String == model }),
              let levels = entry["supported_reasoning_levels"] as? [[String: Any]] else { return requested }
        let supported = levels.compactMap { $0["effort"] as? String }
        return supported.contains(requested) ? requested : supported.contains("medium") ? "medium" : supported.first ?? requested
    }
    /// Codex's own list of models, which it keeps up to date for the account.
    static var modelsCache: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".codex/models_cache.json") }
    /// When Codex has written no list yet: its models of October 2026.
    static let fallbackModels: [(id: String, name: String)] = [
        ("gpt-6.1-sol", "GPT-6.1-Sol"), ("gpt-6-astra", "GPT-6-Astra"), ("gpt-6-sol", "GPT-6-Sol"), ("gpt-6-luna", "GPT-6-Luna"),
        ("gpt-5.6-sol", "GPT-5.6-Sol"), ("gpt-5.6-terra", "GPT-5.6-Terra"), ("gpt-5.6-luna", "GPT-5.6-Luna"),
    ]

    enum CodexError: LocalizedError {
        case notFound, failed(String)

        var errorDescription: String? {
            switch self {
            case .notFound: return "没有找到 Codex（codex 命令）"
            case let .failed(message): return "Codex：\(message)"
            }
        }
    }

    static var executablePath: String? {
        [NSHomeDirectory() + "/.local/bin/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The models Codex lists for choosing (the hidden and internal ones left out) that can think at `effort`, in its
    /// order; the fallback list when Codex has none.
    static func models(fromCache data: Data?) -> [(id: String, name: String)] {
        guard let data, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = object["models"] as? [[String: Any]] else { return fallbackModels }
        let listed: [(id: String, name: String)] = models.compactMap { model in
            guard let id = model["slug"] as? String, model["visibility"] as? String == "list" else { return nil }
            let efforts = (model["supported_reasoning_levels"] as? [[String: Any]])?.compactMap { $0["effort"] as? String }
            guard efforts?.contains("medium") ?? true else { return nil }
            return (id, model["display_name"] as? String ?? id)
        }
        return listed.isEmpty ? fallbackModels : listed
    }

    static var models: [(id: String, name: String)] { models(fromCache: ModelsCacheStore.shared.data(at: modelsCache)) }

    /// Unless the reader chooses another: the quickest to answer a short lookup (about 5 s against GPT-6.1-Sol's 7 s,
    /// measured October 2026), with the same senses chosen.
    static let preferredModel = "gpt-6-luna"

    /// A saved choice survives a missing or refreshed CLI cache. Never silently run another model.
    static func model(in defaults: UserDefaults, among models: [(id: String, name: String)] = Codex.models) -> String {
        model(selected: defaults.string(forKey: modelKey), among: models)
    }

    static func model(selected: String?, among models: [(id: String, name: String)]) -> String {
        if let selected, !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return selected }
        return models.first { $0.id == preferredModel }?.id ?? models.first?.id ?? preferredModel
    }

    static func name(for id: String, among models: [(id: String, name: String)] = Codex.models) -> String {
        models.first { $0.id == id }?.name ?? fallbackModels.first { $0.id == id }?.name ?? id
    }

    static var displayName: String {
        let models = models
        let id = model(in: AppDefaults.store, among: models)
        return "\(name(for: id, among: models))（Codex）"
    }

    /// One answer and nothing else: read-only; Dict's prompt as the instructions, replacing Codex's own for coding
    /// (about 8k tokens a call less, the same time to answer); none of the context it adds for an agent (permissions,
    /// apps, environment, skills, project docs); no tools a lookup has no use for (shell, browser, computer, web
    /// search, plugins, hooks, sub-agents, images); none of the reader's config or rules; no session kept. The
    /// message comes on stdin.
    static func arguments(system: String, model: String, schema: URL?, effort: String = Codex.effort) -> [String] {
        var arguments = ["exec", "--json", "--ephemeral", "--skip-git-repo-check", "--sandbox", "read-only",
                         "--ignore-user-config", "--ignore-rules", "--color", "never",
                         "-m", model, "-c", "model_reasoning_effort=\(supportedEffort(effort, for: model))", "-c", "web_search=disabled",
                         "-c", "instructions=\(tomlString(system))"]
        for setting in ["include_permissions_instructions=false", "include_apps_instructions=false",
                        "include_collaboration_mode_instructions=false", "include_environment_context=false",
                        "skills.include_instructions=false", "skills.bundled.enabled=false", "project_doc_max_bytes=0",
                        "agents.enabled=false", "tools.experimental_request_user_input.enabled=false",
                        "tools.update_plan.enabled=false"] {
            arguments += ["-c", setting]
        }
        for feature in ["shell_tool", "apps", "browser_use", "browser_use_external", "computer_use", "in_app_browser", "plugins",
                        "hooks", "sleep_tool", "tool_suggest", "skill_search", "shell_snapshot", "multi_agent", "multi_agent_v2", "goals",
                        "code_mode", "code_mode_host", "workspace_dependencies", "remote_plugin",
                        "view_image", "image_generation"] {
            arguments += ["--disable", feature]
        }
        if let schema { arguments += ["--output-schema", schema.path] }
        return arguments + ["-"]
    }

    /// `text` as a TOML basic string, which is how `-c` reads a value: JSON's escapes, except that TOML has no `\/`.
    static func tomlString(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data("\"\"".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// Only what Codex needs to find its own login and config: an inherited OPENAI_API_KEY or base URL would take the
    /// request (and the selected text) away from the subscription.
    static var environment: [String: String] { ClaudeCode.environment }

    /// One line of `codex exec --json`: the answer, the end of the turn, or nothing of interest. A failed turn or a
    /// stream error throws; an error item (a feature it can't use) does not.
    static func parse(_ line: String) throws -> ClaudeCode.Event? {
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else { return nil }
        switch type {
        case "item.completed":
            guard let item = object["item"] as? [String: Any], item["type"] as? String == "agent_message",
                  let text = item["text"] as? String else { return nil }
            return .text(text)
        case "turn.completed":
            return .finished(nil)
        case "turn.failed", "error":
            throw CodexError.failed("请求未能完成，请检查 Codex 状态或稍后重试。")
        default:
            return nil
        }
    }

    static func command(system: String, schema: URL?, executable: String? = executablePath,
                        model: String = Codex.model(in: AppDefaults.store), effort: String = Codex.effort) -> ClaudeCode.Command {
        ClaudeCode.Command(executable: executable, arguments: arguments(system: system, model: model, schema: schema, effort: effort),
                           environment: environment, input: { Data($0.utf8) }, parse: parse, notFound: CodexError.notFound,
                           failed: { detail in
                               if detail == "没有读取问题就退出了" || detail.range(of: #"^超过 [0-9]+ 秒未完成$"#, options: .regularExpression) != nil {
                                   return CodexError.failed(detail)
                               }
                               return CodexError.failed("进程未能完成，请检查 Codex 状态或稍后重试。")
                           })
    }

    static func stream(system: String, user: String, model: String = Codex.model(in: AppDefaults.store),
                       effort: String = Codex.effort) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var shown = ""
                    for try await snapshot in snapshots(system: system, user: { user }, schema: nil, model: model, effort: effort) {
                        guard snapshot.hasPrefix(shown) else { throw CodexError.failed("生成内容发生变化，请重新查询") }
                        let delta = String(snapshot.dropFirst(shown.count))
                        if !delta.isEmpty { continuation.yield(delta) }
                        shown = snapshot
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// One schema-constrained answer: `--output-schema` makes the answer that JSON object.
    static func structured(system: String, user: @escaping @Sendable () async throws -> String, schema: [String: Any],
                           executable: String? = executablePath, model: String = Codex.model(in: AppDefaults.store),
                           effort: String = Codex.effort, timing: LookupTiming? = nil) async throws -> [String: Any] {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dict-codex-schema-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: schema).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var text = ""
        for try await event in ClaudeCode.run(command(system: system, schema: file, executable: executable, model: model, effort: effort), user: user,
                                              onStage: { stage in
                                                  timing?.mark(stage)
                                                  if stage == "processLaunched" { timing?.mark("execProcessLaunched") }
                                                  if stage == "sent" { timing?.mark("execSent") }
                                              }, finishOnTurnCompleted: true) {
            // Its answer is its last message.
            if case let .text(message) = event { text = message }
        }
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw CodexError.failed("没有返回结构化结果")
        }
        return object
    }

    /// Full snapshots allow the final authoritative message to replace a provisional streamed object. Fall back
    /// to exec only before a model turn is submitted; a failed in-flight turn never starts a duplicate request.
    static func snapshots(system: String, user: @escaping @Sendable () async throws -> String, schema: [String: Any]?,
                          model: String, effort: String, server: CodexAppServer = .shared,
                          timing: LookupTiming? = nil,
                          execExecutable: String? = Codex.executablePath) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let inherited = timing ?? LookupTiming.current
                let ownsTiming = inherited == nil
                let timing = inherited ?? LookupTiming("Codex")
                let prepared = Task { try await user() }
                defer { prepared.cancel() }
                var previous = ""
                var markedFirstMeaning = false
                func show(_ text: String) {
                    if schema != nil, !markedFirstMeaning, !StructuredPreview.fields(in: text).meaning.isEmpty {
                        markedFirstMeaning = true
                        timing.mark("firstMeaning")
                    }
                    guard text != previous else { return }
                    previous = text
                    continuation.yield(text)
                }
                do {
                    do {
                        for try await text in server.stream(system: system, user: { try await prepared.value }, schema: schema,
                                                           model: model, effort: effort, timing: timing) {
                            try Task.checkCancellation()
                            show(text)
                        }
                    } catch CodexAppServer.ServerError.unavailable(let reason) {
                        try Task.checkCancellation()
                        timing.record(reason: reason)
                        timing.record(path: .execFallback)
                        timing.mark("execFallback")
                        if let schema {
                            let object = try await structured(system: system, user: { try await prepared.value }, schema: schema,
                                                              executable: execExecutable, model: model, effort: effort, timing: timing)
                            show(String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self))
                        } else {
                            for try await event in ClaudeCode.run(command(system: system, schema: nil, executable: execExecutable, model: model, effort: effort),
                                                                  user: { try await prepared.value }, onStage: { stage in
                                timing.mark(stage)
                                if stage == "processLaunched" { timing.mark("execProcessLaunched") }
                                if stage == "sent" { timing.mark("execSent") }
                            }, finishOnTurnCompleted: true) {
                                if case let .text(text) = event { show(previous + text) }
                            }
                        }
                    }
                    try Task.checkCancellation()
                    if ownsTiming { timing.finish("complete") }
                    continuation.finish()
                } catch {
                    if ownsTiming { timing.finish(error is CancellationError || Task.isCancelled ? "cancelled" : "failed") }
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
