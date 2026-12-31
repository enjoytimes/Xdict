import Foundation

/// The question for a model wasn't ready in time (the dictionary requests behind it took too long). Not an engine
/// failure: another engine would wait for the same question, so it ends the request instead of falling back.
struct PreparationTimeout: LocalizedError {
    let seconds: TimeInterval
    var errorDescription: String? { "词典候选超过 \(Int(seconds.rounded(.up))) 秒还没准备好" }
}

/// Bounds an await that may never return: a system call left waiting on another process (ScreenCaptureKit, a CLI).
enum Deadline {
    /// `work`'s value, or `timeout` thrown once `seconds` pass even if `work` never returns or ignores cancellation.
    /// `work` is left running when the deadline passes; whatever it holds stays held until it really ends.
    static func value<T>(within seconds: TimeInterval, timeout: Error,
                         _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let once = OneShot<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                once.attach(continuation)
                let timer = Task {
                    try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                    once.resume(.failure(timeout))
                }
                let worker = Task {
                    do { once.resume(.success(try await work())) } catch { once.resume(.failure(error)) }
                    timer.cancel()
                }
                once.whenResumed { worker.cancel(); timer.cancel() }
            }
        } onCancel: {
            once.resume(.failure(CancellationError()))
        }
    }

    /// Resumes a continuation exactly once, whichever of its racers comes first, even before it is attached.
    final class OneShot<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        private var result: Result<T, Error>?
        private var done = false
        private var onResume: (() -> Void)?

        /// Runs `action` once resumed: now, if that already happened.
        func whenResumed(_ action: @escaping () -> Void) {
            lock.lock()
            if done {
                lock.unlock()
                action()
            } else {
                onResume = action
                lock.unlock()
            }
        }

        func attach(_ continuation: CheckedContinuation<T, Error>) {
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }

        func resume(_ result: Result<T, Error>) {
            lock.lock()
            guard !done else { lock.unlock(); return }
            done = true
            let continuation = self.continuation, action = onResume
            if continuation == nil { self.result = result }
            lock.unlock()
            continuation?.resume(with: result)
            action?()
        }
    }
}
