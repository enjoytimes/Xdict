import Foundation

/// Intent actions run inside the application, not in an extension. Bundle recognition lives here once.
enum PhoneRuntime: Equatable, Sendable {
    case application, actionExtension

    init(bundleURL: URL) {
        self = bundleURL.pathExtension == "appex" ? .actionExtension : .application
    }
}

/// A request's origin is kept until authorization; explicit whitespace is not a clipboard request.
enum PhoneLookupSource: Equatable, Sendable {
    case explicitText, clipboard, screenshotClipboard, shareExtension

    var isShortcutClipboard: Bool { self == .clipboard || self == .screenshotClipboard }
}

enum PhoneInputRisk: Equatable, Sendable {
    case numeric, credentialLike, longText, nonLexical

    var description: String {
        switch self {
        case .numeric: return "数字或验证码"
        case .credentialLike: return "邮箱、链接或疑似认证信息"
        case .longText: return "较长或多行文字"
        case .nonLexical: return "不像普通词句的内容"
        }
    }
}

enum PhoneInputDecision: Equatable, Sendable {
    case empty
    case allowed(String)
    case confirmationRequired(String, PhoneInputRisk)
    case rejected
}

struct PhoneLookupOptions: Equatable, Sendable {
    let allowsNetwork: Bool
    let recordsHistory: Bool
    let allowsLocalModel: Bool

    static let localOnly = Self(allowsNetwork: false, recordsHistory: false, allowsLocalModel: true)

    static func defaults(for source: PhoneLookupSource, store: UserDefaults,
                         trustedSettings: Bool = true) -> Self {
        guard trustedSettings else { return .localOnly }
        guard source.isShortcutClipboard else {
            return Self(allowsNetwork: true, recordsHistory: true, allowsLocalModel: true)
        }
        guard store.bool(forKey: PhoneLookupPolicy.allowNetworkKey) else { return .localOnly }
        return Self(allowsNetwork: true, recordsHistory: store.bool(forKey: PhoneLookupPolicy.recordHistoryKey),
                    allowsLocalModel: true)
    }
}

/// Pure limits and risk assessment, before SelectedTerm can strip meaningful credential punctuation.
/// These heuristics are a confirmation aid, not a claim to recognize every password.
enum PhoneLookupPolicy {
    static let automaticCharacterLimit = 120
    static let automaticWordLimit = 20
    static let absoluteCharacterLimit = 4000
    static let absoluteByteLimit = 64 * 1024
    static let screenshotByteLimit = 20 * 1024 * 1024
    static let screenshotPixelLimit = 40_000_000
    static let screenshotMaxDimension = 3072
    static let candidateLimit = 5
    static let allowNetworkKey = "phone.shortcuts.allowNetwork"
    static let recordHistoryKey = "phone.shortcuts.recordHistory"

    static func assess(_ raw: String, source: PhoneLookupSource) -> PhoneInputDecision {
        guard raw.utf8.count <= absoluteByteLimit else { return .rejected }
        let text = (source.isShortcutClipboard
                    ? SelectedTerm.withoutCitation(raw, from: "com.amazon.Lassen") : raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .empty }
        guard text.count <= absoluteCharacterLimit else { return .rejected }
        guard source.isShortcutClipboard else { return .allowed(text) }
        func matches(_ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
        if matches(#"^[\p{N}\s\-–]+$"#), text.contains(where: \.isNumber) {
            return .confirmationRequired(text, .numeric)
        }
        if matches(#"(?i)(https?://|www\.|\S+@\S+\.[\p{L}]{2,}|\b(?:bearer|basic)\s+\S+|\b(?:api[_-]?key|password|secret|token)\s*[:=]|\bsk-[A-Za-z0-9_-]+)"#)
            || matches(#"(?i)^[a-f0-9]{24,}$"#)
            || matches(#"(?i)^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$"#) {
            return .confirmationRequired(text, .credentialLike)
        }
        if !text.contains(where: \.isWhitespace), text.count >= 24 {
            let categories = [text.contains(where: \.isLowercase), text.contains(where: \.isUppercase),
                              text.contains(where: \.isNumber), text.contains { !$0.isLetter && !$0.isNumber }]
            if categories.filter({ $0 }).count >= 2 || matches(#"^[A-Za-z0-9+/]+={1,2}$"#) {
                return .confirmationRequired(text, .credentialLike)
            }
        }
        if text.count > automaticCharacterLimit || text.split(whereSeparator: \.isWhitespace).count > automaticWordLimit
            || text.contains(where: \.isNewline) {
            return .confirmationRequired(text, .longText)
        }
        // Unknown words and accented letters are normal dictionary inputs; no dictionary membership check.
        if !text.contains(where: \.isLetter)
            || matches(#"[^\p{L}\p{M}\p{N}\s'’\-.,!?;:\"“”‘’()\[\]—–…]"#) {
            return .confirmationRequired(text, .nonLexical)
        }
        return .allowed(text)
    }

    /// The supplied closure is evaluated once, only for nil or the genuinely empty parameter.
    static func resolveInput(_ text: String?, source: PhoneLookupSource = .clipboard,
                             clipboard: () -> String?) -> PhoneInputDecision {
        if let text, !text.isEmpty { return assess(text, source: .explicitText) }
        guard let copied = clipboard() else { return .empty }
        return assess(copied, source: source)
    }

    /// Shared cancellation bridge for synchronous OCR work. A detached task neither inherits cancellation nor
    /// Reference's TaskLocal, so both are explicitly carried across this boundary. The worker still checks at
    /// its decoding/recognition stages, and this final check rejects results returned after parent cancellation.
    static func ocrWorker<T: Sendable>(cancelRecognition: @escaping @Sendable () -> Void,
                                       work: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        let reference = Reference.current
        let worker = Task.detached(priority: .userInitiated) {
            try Reference.pin(reference) {
                try Task.checkCancellation()
                let result = try work()
                try Task.checkCancellation()
                return result
            }
        }
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                let result = try await worker.value
                try Task.checkCancellation()
                return result
            } catch {
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        } onCancel: {
            worker.cancel()
            cancelRecognition()
        }
    }

    static func acceptsImageDimensions(width: Int, height: Int) -> Bool {
        guard width > 0, height > 0 else { return false }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        return !overflow && pixels <= screenshotPixelLimit
    }

    static func candidateDialog(total: Int) -> String {
        total > candidateLimit
            ? "这一页找到 \(total) 句话，以下显示前 \(candidateLimit) 句，查哪一句？"
            : "这一页有 \(total) 句话包含这个词，查哪一句？"
    }

    /// Keep the original UTF-16 target intact and widen display cuts to whole composed characters.
    static func excerpt(_ context: SentenceContext) -> String {
        let ns = context.sentence as NSString
        let start = max(0, min(ns.length, context.target.location) - 40)
        let end = min(ns.length, NSMaxRange(context.target) + 40)
        guard end > start else { return context.sentence }
        let range = ns.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: end - start))
        return (range.location > 0 ? "…" : "") + ns.substring(with: range)
            + (NSMaxRange(range) < ns.length ? "…" : "")
    }
}
