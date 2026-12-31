import Foundation
import Network

/// Passive route observation only: no connectivity probe ever sends a reader's text (or any HTTP request).
/// Unknown/slow startup keeps the normal engine order; only an observed unavailable route selects offline mode.
enum Connectivity {
    /// Each observation owns a fresh monitor. Updates must be delivered asynchronously, as NWPathMonitor does.
    protocol Monitor: AnyObject {
        func start(onUpdate: @escaping @Sendable (NWPath.Status) -> Void)
        func cancel()
    }

    struct Dependencies {
        var makeMonitor: () -> any Monitor
        var scheduleTimeout: (@escaping @Sendable () -> Void) -> Void

        static var live: Self {
            Self(makeMonitor: { PathMonitor() }, scheduleTimeout: { timeout in
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1, execute: timeout)
            })
        }
    }

    static func isOffline() async throws -> Bool {
        try Task.checkCancellation()
        return try await SharedMonitor.shared.isOffline()
    }

    /// Long-lived passive route monitor for live lookups: avoids cold-starting a new `NWPathMonitor` on every
    /// lookup stage and TTS tap while staying strictly passive (zero network traffic).
    private final class SharedMonitor: @unchecked Sendable {
        static let shared = SharedMonitor()
        private let lock = NSLock()
        private var monitor: NWPathMonitor?
        private var monitorID = UUID()
        private var status: NWPath.Status?
        private var waiters: [UUID: Deadline.OneShot<Bool>] = [:]

        func isOffline() async throws -> Bool {
            try Task.checkCancellation()
            let waiterID = UUID()
            let (cached, once, startedID): (NWPath.Status?, Deadline.OneShot<Bool>?, UUID?) = lock.withLock {
                if let status { return (status, nil, nil) }
                if monitor == nil {
                    let id = UUID()
                    let m = NWPathMonitor()
                    m.pathUpdateHandler = { [weak self] path in self?.update(path.status, from: id) }
                    m.start(queue: DispatchQueue.global(qos: .utility))
                    monitor = m
                    monitorID = id
                }
                let waiter = Deadline.OneShot<Bool>()
                waiters[waiterID] = waiter
                return (nil, waiter, monitorID)
            }
            if let cached { return cached == .unsatisfied }
            guard let once, let startedID else { return false }
            once.whenResumed { [weak self] in self?.removeWaiter(waiterID) }

            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { [weak self] in
                once.resume(.success(false))
                self?.resetIfStalled(startedID)
            }
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    once.attach(continuation)
                }
            } onCancel: {
                once.resume(.failure(CancellationError()))
            }
        }

        private func removeWaiter(_ id: UUID) {
            lock.withLock { _ = waiters.removeValue(forKey: id) }
        }

        private func resetIfStalled(_ id: UUID) {
            let stalled: NWPathMonitor? = lock.withLock {
                guard status == nil, monitorID == id else { return nil }
                let old = monitor
                monitor = nil
                return old
            }
            stalled?.cancel()
        }

        private func update(_ newStatus: NWPath.Status, from id: UUID) {
            let pending: [Deadline.OneShot<Bool>] = lock.withLock {
                guard monitorID == id else { return [] }
                status = newStatus
                let all = Array(waiters.values)
                waiters.removeAll()
                return all
            }
            let offline = newStatus == .unsatisfied
            for waiter in pending { waiter.resume(.success(offline)) }
        }
    }

    static func isOffline(dependencies: Dependencies) async throws -> Bool {
        try Task.checkCancellation()
        let observation = Observation(monitor: dependencies.makeMonitor(), scheduleTimeout: dependencies.scheduleTimeout)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                observation.start(continuation)
            }
        } onCancel: {
            observation.finish(.failure(CancellationError()))
        }
    }

    private final class PathMonitor: Monitor {
        private let monitor = NWPathMonitor()

        func start(onUpdate: @escaping @Sendable (NWPath.Status) -> Void) {
            monitor.pathUpdateHandler = { onUpdate($0.status) }
            monitor.start(queue: DispatchQueue.global(qos: .utility))
        }

        func cancel() { monitor.cancel() }
    }

    private final class Observation: @unchecked Sendable {
        private let lock = NSLock()
        private let monitor: any Monitor
        private let scheduleTimeout: (@escaping @Sendable () -> Void) -> Void
        private var continuation: CheckedContinuation<Bool, Error>?
        private var result: Result<Bool, Error>?

        init(monitor: any Monitor, scheduleTimeout: @escaping (@escaping @Sendable () -> Void) -> Void) {
            self.monitor = monitor
            self.scheduleTimeout = scheduleTimeout
        }

        func start(_ continuation: CheckedContinuation<Bool, Error>) {
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
                return
            }
            self.continuation = continuation
            // Install/start under the lock so cancellation cannot cancel before start and leak a monitor.
            monitor.start { [weak self] status in
                self?.finish(.success(status == .unsatisfied))
            }
            lock.unlock()
            scheduleTimeout { [weak self] in
                self?.finish(.success(false))
            }
        }

        func finish(_ result: Result<Bool, Error>) {
            lock.lock()
            guard self.result == nil else { lock.unlock(); return }
            self.result = result
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            monitor.cancel()
            continuation?.resume(with: result)
        }
    }
}
