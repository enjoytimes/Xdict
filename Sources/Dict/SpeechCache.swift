import CryptoKit
import Foundation

/// A voice's audio already made, by sentence and voice, so reading a sentence again starts at once. Kept in the
/// caches folder (the system may empty it), at most `limit` bytes after a trim, the least recently played going first.
final class SpeechCache: @unchecked Sendable {
    let directory: URL
    private let lock = NSLock()
    private var byteLimit: Int
    private var writesSinceTrim = 0

    var limit: Int {
        get {
            lock.lock()
            defer { lock.unlock() }
            return byteLimit
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            byteLimit = newValue
        }
    }

    init(directory: URL, limit: Int = 50_000_000) {
        self.directory = directory
        self.byteLimit = limit
    }

    static let shared = SpeechCache(directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Dict/Speech", isDirectory: true))

    static func key(for text: String, voice: String) -> String {
        let normalized = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return SHA256.hash(data: Data("v1|\(voice)|\(normalized)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func audio(for key: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        let url = directory.appendingPathComponent(key)
        guard let data = try? Data(contentsOf: url) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return data
    }

    func store(_ data: Data, for key: String) {
        lock.lock()
        defer { lock.unlock() }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appendingPathComponent(key), options: .atomic)
        } catch {
            return
        }
        writesSinceTrim += 1
        if writesSinceTrim == 16 { trimLocked() }
    }

    /// Enforces the byte limit now; otherwise directory scans happen only every 16 successful writes.
    func trim() {
        lock.lock()
        defer { lock.unlock() }
        trimLocked()
    }

    /// Caller holds `lock`, including while reading and touching audio, so eviction cannot race a cache operation.
    private func trimLocked() {
        writesSinceTrim = 0
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return }
        var entries = files.compactMap { url -> (URL, Int, Date)? in
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            return (url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(0) { $0 + $1.1 }
        entries.sort { $0.2 < $1.2 }
        for (url, size, _) in entries where total > byteLimit {
            do {
                try FileManager.default.removeItem(at: url)
                total -= size
            } catch {
                continue
            }
        }
    }
}
