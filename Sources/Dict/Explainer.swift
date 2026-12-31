import Foundation

/// Chooses the model that writes the explanation. If the chosen engine fails before producing any text
/// (not installed, logged out, no key, usage limit, offline), the same prompt goes to the local model and the
/// reason is returned as a note. Which engines exist and how they are called is the platform's
/// (`ModelTransports.live`: MacEngines.swift on the Mac, the iPhone app's own on iPhone).
@MainActor
enum Explainer {
    enum Engine: String, CaseIterable, Identifiable {
        /// Mac: Claude Code CLI in headless mode, on the Claude subscription.
        case claudeCode
        /// Mac: Codex CLI (`codex exec`), on the ChatGPT subscription.
        case codex
        /// Mac: Anthropic API via the `ant` CLI's OAuth login, billed per use.
        case claudeAPI
        /// iPhone: the reader's own API keys, billed per use by each provider.
        case anthropic, openAI, xAI, deepSeek
        /// Ollama on the Mac; Apple's on-device model on iPhone.
        case local

        var id: String { rawValue }

        var title: String {
            switch self {
            case .claudeCode: return "Claude Code（订阅额度）"
            case .codex: return "Codex（ChatGPT 订阅额度）"
            case .claudeAPI: return "Anthropic API（按用量计费）"
            case .anthropic: return "Anthropic（Claude）"
            case .openAI: return "OpenAI"
            case .xAI: return "xAI（Grok）"
            case .deepSeek: return "DeepSeek"
            case .local:
                #if os(macOS)
                return "本地模型（Ollama）"
                #else
                return "本机模型（Apple）"
                #endif
            }
        }

        /// The engines this platform offers, in the order the settings list them.
        static var offered: [Engine] {
            #if os(macOS)
            return [.claudeCode, .codex, .claudeAPI, .local]
            #else
            return [.anthropic, .openAI, .xAI, .deepSeek, .local]
            #endif
        }
    }

    nonisolated static var engine: Engine {
        get { engine(in: AppDefaults.store) }
        set { AppDefaults.store.set(newValue.rawValue, forKey: "engine") }
    }

    /// The one engine chosen (the iPhone's setting; on the Mac, before the list).
    nonisolated static func engine(in defaults: UserDefaults) -> Engine {
        let stored = defaults.string(forKey: "engine").flatMap(Engine.init(rawValue:))
        #if os(macOS)
        return stored ?? .claudeCode
        #else
        return stored ?? .anthropic
        #endif
    }

    nonisolated static let enginesKey = "engines"

    /// The engines a lookup tries, in order, each failure handing it to the next: on the Mac the ones switched on in
    /// 设置 › 释义, in the order dragged there; until that list is set, and on iPhone, the one engine chosen and then
    /// the local model.
    nonisolated static var engines: [Engine] {
        get { engines(in: AppDefaults.store) }
        set { AppDefaults.store.set(newValue.map(\.rawValue), forKey: enginesKey) }
    }

    nonisolated static func engines(in defaults: UserDefaults) -> [Engine] {
        #if os(macOS)
        if let stored = defaults.stringArray(forKey: enginesKey) {
            var seen = Set<Engine>()
            let list = stored.compactMap(Engine.init(rawValue:)).filter { Engine.offered.contains($0) && seen.insert($0).inserted }
            if !list.isEmpty { return list }
        }
        #endif
        return chain(engine(in: defaults))
    }

    /// 设置 › 释义's list: the engines switched on, in order, and the ones that aren't. At least one stays on.
    struct Order: Equatable {
        private(set) var enabled: [Engine]

        init(_ enabled: [Engine]) { self.enabled = enabled }

        /// Off, in the order the settings list engines.
        var disabled: [Engine] { Engine.offered.filter { !enabled.contains($0) } }

        var canDisable: Bool { enabled.count > 1 }

        mutating func disable(_ engine: Engine) {
            guard canDisable else { return }
            enabled.removeAll { $0 == engine }
        }

        /// Switched on, it is tried last.
        mutating func enable(_ engine: Engine) {
            guard !enabled.contains(engine) else { return }
            enabled.append(engine)
        }

        mutating func move(_ engine: Engine, onto target: Engine) {
            enabled.move(engine, onto: target)
        }
    }

    /// One engine, then the local model it falls back to (what `--engine` asks of the self-test).
    nonisolated static func chain(_ engine: Engine) -> [Engine] {
        engine == .local ? [.local] : [engine, .local]
    }

    /// How long a model's question may take to prepare (the dictionary requests behind it).
    nonisolated static let preparationTimeout: TimeInterval = 30

    /// Streams the explanation from the first of `engines` that answers, each failure handing it to the next.
    /// `onNote` reports each fallback as it happens. A reader who moved on (cancellation) is never answered by the
    /// next engine instead, and text already shown is never followed by another engine's.
    static func run(system: String, user: String, localModel: String, engines: [Engine] = Explainer.engines,
                    transports: ModelTransports = .live,
                    onEngine: (String) -> Void, onNote: (String) -> Void, onChunk: (String) -> Void) async throws {
        let transports = transports.snapshot?() ?? transports
        let (engines, routed) = try await requestRoute(engines, transports: transports, onNote: onNote)
        let local = routed.local
        for (index, engine) in engines.enumerated() {
            try Task.checkCancellation()
            let next = engines.dropFirst(index + 1).first
            if engine != .local, !transports.isAvailable(engine) {
                guard let next else { throw ExplainerError.notSetUp(engine.title) }
                onNote("\(engine.title)未设置，已改用\(fallbackName(next))。")
                continue
            }
            let name = engine == .local ? transports.localName(localModel) : transports.displayName(engine)
            onEngine(name)
            let stream = engine == .local ? local(localModel, system, user, nil) : transports.stream(engine, system, user)
            var produced = false
            do {
                for try await chunk in stream {
                    try Task.checkCancellation()
                    produced = produced || !chunk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    onChunk(chunk)
                }
                // A cancelled stream ends without an error, which reads like an empty answer.
                try Task.checkCancellation()
                if produced { return }
                guard let next else { throw ExplainerError.empty(engine == .local ? localModel : name) }
                onNote("\(engine.title)没有返回内容，已改用\(fallbackName(next))。")
            } catch {
                // Text already shown stays; the error is reported with it rather than replaced by another model.
                if produced || error is CancellationError || Task.isCancelled { throw error }
                guard let next else { throw error }
                onNote("\(engine.title)不可用：\(error.localizedDescription)。已改用\(fallbackName(next))。")
            }
        }
        throw ExplainerError.noEngine
    }

    /// Decide once per request, without changing saved preferences. Platform transports opt in: the phone's
    /// local Apple model keeps its existing policy, while the Mac's offline route must be strictly loopback.
    private static func requestRoute(_ engines: [Engine], transports: ModelTransports,
                                     onNote: (String) -> Void) async throws -> ([Engine], ModelTransports) {
        try Task.checkCancellation()
        guard let offlineLocal = transports.offlineLocal, try await transports.isOffline() else {
            try Task.checkCancellation()
            return (engines, transports)
        }
        try Task.checkCancellation()
        onNote("网络不可用，已改用本地模型。")
        var routed = transports
        routed.local = offlineLocal
        return ([.local], routed)
    }

    /// How a note names the engine taking over.
    nonisolated static func fallbackName(_ engine: Engine) -> String {
        engine == .local ? "本地模型" : engine.title
    }

    enum ExplainerError: LocalizedError {
        case empty(String)
        case notSetUp(String)
        case noEngine

        var errorDescription: String? {
            switch self {
            case let .empty(model): return "\(model) 没有返回内容"
            case let .notSetUp(engine): return "\(engine)未设置"
            case .noEngine: return "设置 › 释义 里没有启用任何引擎"
            }
        }
    }

    /// A schema-constrained answer, with the same fallback to the local model. A reply that isn't a complete
    /// JSON object counts as a failure; partial output from one engine is never mixed with another's.
    static func structured(system: String, user: String, schema: [String: Any], localModel: String,
                           engines: [Engine] = Explainer.engines, transports: ModelTransports = .live,
                           onEngine: (String) -> Void, onNote: (String) -> Void,
                           onPartial: (String) -> Void = { _ in }) async throws -> [String: Any] {
        try await structured(system: system, user: user, schema: schema, localModel: localModel, engines: engines, transports: transports,
                             onEngine: onEngine, onNote: onNote, onPartial: onPartial, validate: { $0 })
    }

    /// The same, read by `validate`: an answer it rejects is a failure of that engine, so Claude's goes to the
    /// local model like any other failure.
    static func structured<T>(system: String, user: String, schema: [String: Any], localModel: String,
                              engines: [Engine] = Explainer.engines, transports: ModelTransports = .live,
                              onEngine: (String) -> Void, onNote: (String) -> Void,
                              onPartial: (String) -> Void = { _ in },
                              validate: ([String: Any]) async throws -> T) async throws -> T {
        try await structured(system: system, user: { user }, schema: schema, localModel: localModel, engines: engines,
                             transports: transports, onEngine: onEngine, onNote: onNote, onPartial: onPartial, validate: validate)
    }

    /// The same, with the user message produced while Claude Code starts: its launch overlaps whatever
    /// `user` waits for. The message is made once and reused if the local model takes over.
    /// - Parameter preparationTimeout: how long the message may take, for whichever engine waits for it; past it the
    ///   request ends with `PreparationTimeout` rather than falling back.
    static func structured<T>(system: String, user makeUser: @escaping @Sendable () async throws -> String, schema: [String: Any],
                              localModel: String, engines: [Engine] = Explainer.engines,
                              preparationTimeout: TimeInterval = Explainer.preparationTimeout, transports: ModelTransports = .live,
                              onEngine: (String) -> Void, onNote: (String) -> Void,
                              onPartial: (String) -> Void = { _ in },
                              validate: ([String: Any]) async throws -> T) async throws -> T {
        let message = Task {
            try await Deadline.value(within: preparationTimeout, timeout: PreparationTimeout(seconds: preparationTimeout), makeUser)
        }
        return try await withTaskCancellationHandler {
            try await structured(system: system, message: message, schema: schema, localModel: localModel, engines: engines,
                                 transports: transports, onEngine: onEngine, onNote: onNote, onPartial: onPartial, validate: validate)
        } onCancel: { message.cancel() }
    }

    private static func structured<T>(system: String, message: Task<String, Error>, schema: [String: Any], localModel: String,
                                      engines: [Engine], transports: ModelTransports, onEngine: (String) -> Void, onNote: (String) -> Void,
                                      onPartial: (String) -> Void,
                                      validate: ([String: Any]) async throws -> T) async throws -> T {
        let transports = transports.snapshot?() ?? transports
        let (engines, routed) = try await requestRoute(engines, transports: transports, onNote: onNote)
        let local = routed.local
        for (index, engine) in engines.enumerated() {
            let next = engines.dropFirst(index + 1).first
            do {
                if engine == .local {
                    // The message can arrive after the reader moved on: awaiting a task doesn't throw for our own
                    // cancellation.
                    let user = try await message.value
                    try Task.checkCancellation()
                    onEngine(transports.localName(localModel))
                    var text = ""
                    for try await chunk in local(localModel, system, user, schema) {
                        try Task.checkCancellation()
                        text += chunk
                    }
                    try Task.checkCancellation()
                    return try await validate(try jsonObject(text))
                }
                guard transports.isAvailable(engine) else {
                    guard let next else { throw ExplainerError.notSetUp(engine.title) }
                    onNote("\(engine.title)未设置，已改用\(fallbackName(next))。")
                    continue
                }
                onEngine(transports.displayName(engine))
                if let stream = transports.structuredStream(engine, system, { try await message.value }, schema) {
                    var text = ""
                    for try await snapshot in stream {
                        try Task.checkCancellation()
                        text = snapshot
                        onPartial(snapshot)
                    }
                    try Task.checkCancellation()
                    return try await validate(try jsonObject(text))
                }
                let object = try await transports.structured(engine, system, { try await message.value }, schema)
                try Task.checkCancellation()
                return try await validate(object)
            } catch {
                onPartial("")
                if error is CancellationError || Task.isCancelled || error is PreparationTimeout { throw error }
                guard let next else { throw error }
                onNote("\(engine.title)不可用：\(error.localizedDescription)。已改用\(fallbackName(next))。")
            }
        }
        throw ExplainerError.noEngine
    }

    nonisolated static func jsonObject(_ text: String) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw SenseSelection.SelectionError.malformed
        }
        return object
    }
}

/// One preference for every engine's fallback notice; hiding a notice never changes engine order or fallback.
enum FallbackReminders {
    // Keep 1.11.1's storage keys so existing daily/permanent choices apply to the shared setting too.
    static let neverKey = "claudeCodeNeverRemind"
    static let untilKey = "claudeCodeRemindAfter"

    static func isVisible(in defaults: UserDefaults, now: Date = Date()) -> Bool {
        isVisible(never: defaults.bool(forKey: neverKey), until: defaults.double(forKey: untilKey), now: now)
    }

    static func isVisible(never: Bool, until: Double, now: Date) -> Bool {
        !never && until <= now.timeIntervalSince1970
    }

    static func silenceToday(in defaults: UserDefaults, now: Date = Date(), calendar: Calendar = .current) {
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))!
        defaults.set(tomorrow.timeIntervalSince1970, forKey: untilKey)
    }
}

/// The model calls behind the engines. Tests pass their own; each platform defines `live`.
struct ModelTransports {
    /// Freeze request settings together with the displayed model name before awaiting any work.
    var snapshot: (() -> ModelTransports)? = nil
    var isAvailable: (Explainer.Engine) -> Bool
    /// The model's name as the card shows it ("Claude Sonnet 5.5（Claude Code）").
    var displayName: (Explainer.Engine) -> String = { $0.title }
    /// The local model's name as the card shows it, from the model setting (the Mac's Ollama model).
    var localName: (String) -> String = { $0 }
    /// The chosen remote engine, streaming text.
    var stream: (Explainer.Engine, _ system: String, _ user: String) -> AsyncThrowingStream<String, Error>
    /// The chosen remote engine, one schema-constrained object.
    var structured: (Explainer.Engine, _ system: String, _ user: @escaping @Sendable () async throws -> String,
                     _ schema: [String: Any]) async throws -> [String: Any]
    /// The local model, streaming text; with a schema the text is one JSON object.
    var local: (_ model: String, _ system: String, _ user: String, _ format: [String: Any]?) -> AsyncThrowingStream<String, Error>
    /// Only observed network-path loss, never an individual provider's failure, activates offline routing.
    var isOffline: () async throws -> Bool = { false }
    /// Opt-in strictly local transport, independent of enabled engines and never followed by a remote fallback.
    var offlineLocal: ((_ model: String, _ system: String, _ user: String, _ format: [String: Any]?) -> AsyncThrowingStream<String, Error>)? = nil
    /// Optional structured snapshots, provisional until final validation succeeds.
    var structuredStream: (Explainer.Engine, String, @escaping @Sendable () async throws -> String,
                           [String: Any]) -> AsyncThrowingStream<String, Error>? = { _, _, _, _ in nil }
}

extension Array where Element: Equatable {
    /// `element` dropped on `target` (both in the list) takes its place: above it when dragged up, below it when
    /// dragged down, as rows reordered in 设置 do.
    mutating func move(_ element: Element, onto target: Element) {
        guard let from = firstIndex(of: element), let to = firstIndex(of: target), from != to else { return }
        move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
    }
}
