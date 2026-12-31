import Foundation
import Testing
@testable import Dict

struct AuditSecurityLifecycleTests {
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(condition())
    }

    @Test func idleConnectionStopsAfterLastUser() async throws {
        let connection = try CodexAppServer.Connection(executable: "/bin/sleep", arguments: ["30"], idleLimit: 0.03)
        defer { connection.stopSynchronously() }
        #expect(connection.acquireUser())
        try await Task.sleep(nanoseconds: 80_000_000)
        #expect(connection.isAlive)
        connection.releaseUser()
        try await waitUntil { !connection.isAlive }
        #expect(!connection.acquireUser())
    }

    @Test func reacquiringCancelsOldIdleDeadline() async throws {
        let connection = try CodexAppServer.Connection(executable: "/bin/sleep", arguments: ["30"], idleLimit: 0.08)
        defer { connection.stopSynchronously() }
        #expect(connection.acquireUser())
        connection.releaseUser()
        #expect(connection.acquireUser())
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(connection.isAlive)
        connection.releaseUser()
        try await waitUntil { !connection.isAlive }
    }

    @Test func turnPreventsIdleStopAndRetirementWaitsForRelease() async throws {
        let connection = try CodexAppServer.Connection(executable: "/bin/sleep", arguments: ["30"], idleLimit: 0.02)
        defer { connection.stopSynchronously() }
        #expect(connection.acquireUser())
        let turn = CodexAppServer.Turn(timing: LookupTiming("security-lifecycle"), onSnapshot: { _ in })
        connection.register("thread", turn: turn)
        connection.releaseUser()
        try await Task.sleep(nanoseconds: 60_000_000)
        #expect(connection.isAlive)
        connection.retire()
        #expect(connection.isAlive)
        #expect(!connection.acquireUser())
        connection.release("thread", turn: turn)
        try await waitUntil { !connection.isAlive }
    }

    @Test func synchronousShutdownKillsChildIgnoringTERM() throws {
        let connection = try CodexAppServer.Connection(executable: "/usr/bin/python3", arguments: [
            "-c", "import signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); print('ready',flush=True); time.sleep(30)"
        ])
        // Give the fixture time to install its handler before testing escalation.
        Thread.sleep(forTimeInterval: 0.15)
        let start = ProcessInfo.processInfo.systemUptime
        connection.stopSynchronously(grace: 0.03)
        #expect(!connection.isAlive)
        #expect(!connection.hasRunningProcess)
        #expect(ProcessInfo.processInfo.systemUptime - start < 2)
        connection.stopSynchronously()
    }

    @Test func terminalRegistryShutdownIncludesOpeningChildrenAndPreventsLaunch() throws {
        let registry = CodexAppServer.ProcessRegistry()
        let connection = try registry.open(executable: "/bin/sleep", arguments: ["30"], idleLimit: 600)
        registry.shutdown()
        #expect(!connection.isAlive)
        #expect(!connection.hasRunningProcess)
        #expect(throws: CancellationError.self) {
            _ = try registry.open(executable: "/bin/sleep", arguments: ["30"], idleLimit: 600)
        }
    }
}
