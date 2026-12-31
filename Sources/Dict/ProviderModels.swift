import Foundation

/// What a provider's `/models` list offers for writing an explanation: its chat models, in the provider's order.
enum ProviderModels {
    /// Models for something other than chat: embeddings, speech, images, moderation, realtime audio, and models
    /// only the Responses API serves.
    private static let notChat = ["embedding", "whisper", "tts", "dall-e", "imag", "audio", "realtime", "transcribe",
                                  "moderation", "search", "davinci", "babbage", "codex", "computer-use"]

    static func chatModels(from data: Data) throws -> [String] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw StreamParser.Failure.unreadable }
        if let error = object["error"] as? [String: Any] {
            throw StreamParser.Failure.provider(error["message"] as? String ?? error["type"] as? String ?? "未知错误")
        }
        guard let models = object["data"] as? [[String: Any]] else { throw StreamParser.Failure.unreadable }
        return models.compactMap { $0["id"] as? String }.filter { id in
            let lowered = id.lowercased()
            return !notChat.contains { lowered.contains($0) }
        }
    }
}
