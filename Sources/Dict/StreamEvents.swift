import Foundation

/// Reads a provider's server-sent events (Anthropic Messages, or OpenAI-compatible chat completions) line by line.
/// An answer is complete only when the stream says so; a stream cut short, stopped at the length limit, refused
/// or filtered, or holding an event that can't be read is a failure, never passed off as a finished explanation.
struct StreamParser {
    enum Kind { case anthropic, chatCompletions }

    enum Failure: LocalizedError, Equatable {
        case cut, length, refused, provider(String), unreadable

        var errorDescription: String? {
            switch self {
            case .cut: return "回复中途断开，没有收完"
            case .length: return "回复超出长度上限，被截断了"
            case .refused: return "模型拒绝回答，或回复被内容过滤拦下"
            case let .provider(message): return "服务出错：\(message)"
            case .unreadable: return "回复无法解析"
            }
        }
    }

    let kind: Kind
    private(set) var isComplete = false

    init(kind: Kind) { self.kind = kind }

    /// The text a line adds, if any. Throws as soon as the stream shows it won't finish properly.
    mutating func feed(_ line: String) throws -> String? {
        // Event names, comments and the blank lines between events carry nothing; neither does anything after the end.
        guard !isComplete, line.hasPrefix("data:") else { return nil }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if kind == .chatCompletions, payload == "[DONE]" {
            isComplete = true
            return nil
        }
        guard let event = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else { throw Failure.unreadable }
        if let error = event["error"] as? [String: Any] {
            throw Failure.provider(error["message"] as? String ?? error["type"] as? String ?? "未知错误")
        }
        switch kind {
        case .anthropic: return try anthropic(event)
        case .chatCompletions: return try chatCompletion(event)
        }
    }

    /// Called when the stream ends: an end the stream didn't announce is a cut.
    func finish() throws {
        guard isComplete else { throw Failure.cut }
    }

    private mutating func anthropic(_ event: [String: Any]) throws -> String? {
        switch event["type"] as? String {
        case "content_block_delta":
            guard let delta = event["delta"] as? [String: Any], delta["type"] as? String == "text_delta" else { return nil }
            // A text delta without its text is a piece of the answer lost, not one to skip.
            guard let text = delta["text"] as? String else { throw Failure.unreadable }
            return text
        case "message_delta":
            switch (event["delta"] as? [String: Any])?["stop_reason"] as? String {
            case "max_tokens": throw Failure.length
            case "refusal": throw Failure.refused
            default: return nil
            }
        case "message_stop":
            isComplete = true
            return nil
        default:
            return nil
        }
    }

    private mutating func chatCompletion(_ chunk: [String: Any]) throws -> String? {
        guard let choice = (chunk["choices"] as? [[String: Any]])?.first else { return nil }
        switch choice["finish_reason"] as? String {
        case nil: break
        case "stop": isComplete = true
        case "length": throw Failure.length
        case "content_filter": throw Failure.refused
        case let other?: throw Failure.provider("finish_reason \(other)")
        }
        let text = (choice["delta"] as? [String: Any])?["content"] as? String
        return text?.isEmpty == false ? text : nil
    }
}
