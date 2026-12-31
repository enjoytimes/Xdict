import XCTest
import Network
@testable import Dict

final class ConnectivityTests: XCTestCase {
    private final class Harness: Connectivity.Monitor, @unchecked Sendable {
        private let lock = NSLock()
        private var update: (@Sendable (NWPath.Status) -> Void)?
        private var timeout: (@Sendable () -> Void)?
        private var starts = 0
        private var cancellations = 0
        let ready = XCTestExpectation(description: "monitor started and timeout installed")

        var counts: (starts: Int, cancellations: Int) {
            lock.lock()
            defer { lock.unlock() }
            return (starts, cancellations)
        }

        var dependencies: Connectivity.Dependencies {
            .init(makeMonitor: { self }, scheduleTimeout: { callback in
                self.lock.lock()
                self.timeout = callback
                self.lock.unlock()
                self.ready.fulfill()
            })
        }

        func start(onUpdate: @escaping @Sendable (NWPath.Status) -> Void) {
            lock.lock()
            starts += 1
            update = onUpdate
            lock.unlock()
        }

        func cancel() {
            lock.lock()
            cancellations += 1
            lock.unlock()
        }

        // Retain callbacks after cancellation to exercise already-enqueued/late events.
        func emit(_ status: NWPath.Status) {
            lock.lock()
            let callback = update
            lock.unlock()
            callback?(status)
        }

        func fireTimeout() {
            lock.lock()
            let callback = timeout
            lock.unlock()
            callback?()
        }
    }

    func testOnlyUnsatisfiedMeansOffline() async throws {
        for (status, expected) in [(NWPath.Status.satisfied, false), (.requiresConnection, false), (.unsatisfied, true)] {
            let harness = Harness()
            let task = Task { try await Connectivity.isOffline(dependencies: harness.dependencies) }
            await fulfillment(of: [harness.ready], timeout: 2)
            harness.emit(status)
            let offline = try await task.value
            XCTAssertEqual(offline, expected)
            XCTAssertEqual(harness.counts.starts, 1)
            XCTAssertEqual(harness.counts.cancellations, 1)
        }
    }

    func testUnknownRouteTimesOutWithoutSelectingOffline() async throws {
        let harness = Harness()
        let task = Task { try await Connectivity.isOffline(dependencies: harness.dependencies) }
        await fulfillment(of: [harness.ready], timeout: 2)
        harness.fireTimeout()
        harness.emit(.unsatisfied)
        harness.fireTimeout()
        let offline = try await task.value
        XCTAssertFalse(offline)
        XCTAssertEqual(harness.counts.cancellations, 1)
    }

    func testFirstStatusWinsOverLaterStatusAndTimeout() async throws {
        let harness = Harness()
        let task = Task { try await Connectivity.isOffline(dependencies: harness.dependencies) }
        await fulfillment(of: [harness.ready], timeout: 2)
        harness.emit(.unsatisfied)
        harness.emit(.satisfied)
        harness.fireTimeout()
        let offline = try await task.value
        XCTAssertTrue(offline)
        XCTAssertEqual(harness.counts.cancellations, 1)
    }

    func testAlreadyCancelledTaskDoesNotCreateMonitor() async {
        let harness = Harness()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Connectivity.isOffline(dependencies: harness.dependencies)
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(harness.counts.starts, 0)
        XCTAssertEqual(harness.counts.cancellations, 0)
    }

    func testCancellationBeforeContinuationInstallationNeverStartsMonitor() async {
        let harness = Harness()
        var dependencies = harness.dependencies
        dependencies.makeMonitor = {
            // Runs between the initial cancellation check and cancellation-handler installation.
            withUnsafeCurrentTask { $0?.cancel() }
            return harness
        }
        do {
            _ = try await Task { try await Connectivity.isOffline(dependencies: dependencies) }.value
            XCTFail("Expected cancellation")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(harness.counts.starts, 0)
        XCTAssertEqual(harness.counts.cancellations, 1)
    }

    func testCancellationWinsOverQueuedStatusAndTimeout() async {
        let harness = Harness()
        let task = Task { try await Connectivity.isOffline(dependencies: harness.dependencies) }
        await fulfillment(of: [harness.ready], timeout: 2)
        task.cancel()
        harness.emit(.unsatisfied)
        harness.fireTimeout()
        harness.emit(.satisfied)
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(harness.counts.cancellations, 1)
    }

    func testCompletedStatusWinsOverCancellation() async throws {
        let harness = Harness()
        let task = Task { try await Connectivity.isOffline(dependencies: harness.dependencies) }
        await fulfillment(of: [harness.ready], timeout: 2)
        harness.emit(.unsatisfied)
        task.cancel()
        harness.fireTimeout()
        let offline = try await task.value
        XCTAssertTrue(offline)
        XCTAssertEqual(harness.counts.cancellations, 1)
    }

    func testTimeoutWinsOverCancellation() async throws {
        let harness = Harness()
        let task = Task { try await Connectivity.isOffline(dependencies: harness.dependencies) }
        await fulfillment(of: [harness.ready], timeout: 2)
        harness.fireTimeout()
        task.cancel()
        let offline = try await task.value
        XCTAssertFalse(offline)
        XCTAssertEqual(harness.counts.cancellations, 1)
    }
}
