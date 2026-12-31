import Foundation

/// The `--readpoint` report: written by the main task, by capture traces on other threads, and read by a watchdog on
/// a global queue, so every access takes the lock. Each change is written to the report file at once: a stage that
/// never returns still leaves the ones before it on record.
final class ProbeReport: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    private let path: String?

    init(path: String? = nil) { self.path = path }

    func append(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        lines.append(line)
        // Written under the lock: otherwise an older snapshot could land after a newer one and drop its lines.
        write(lines.joined(separator: "\n"))
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return lines.joined(separator: "\n")
    }

    private func write(_ text: String) {
        guard let path else { return }
        do { try text.write(toFile: path, atomically: true, encoding: .utf8) } catch {
            FileHandle.standardError.write(Data("readpoint: can't write \(path): \(error)\n".utf8))
        }
    }
}
