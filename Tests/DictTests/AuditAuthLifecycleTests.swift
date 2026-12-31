import Foundation
import XCTest
@testable import Dict

@MainActor
final class AuditSecurityLifecycleTests_Auth: XCTestCase {
    private func child(_ script: String) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.standardError = FileHandle.nullDevice
        return process
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(3)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    private func stubbornChild(_ login: AuthLoginLifecycle) async -> Process {
        let process = child("trap '' TERM; printf ready; exec /bin/sleep 30")
        let output = Pipe()
        process.standardOutput = output
        login.start(process)
        // Do not cancel until the child has installed its TERM disposition.
        let ready = await Task.detached { output.fileHandleForReading.availableData }.value
        XCTAssertEqual(String(data: ready, encoding: .utf8), "ready")
        return process
    }

    func testCancelRetainsChildUntilBoundedKill() async {
        let login = AuthLoginLifecycle(terminationGrace: 0.05, isConfigured: { false })
        let process = await stubbornChild(login)
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        XCTAssertTrue(login.process === process)
        login.cancel()
        XCTAssertNil(login.process)
        XCTAssertFalse(login.loggingIn)
        XCTAssertEqual(login.message, "已取消登录")
        let stopped = await waitUntil { !process.isRunning }
        XCTAssertTrue(stopped)
        if stopped { XCTAssertEqual(process.terminationStatus, SIGKILL) }
    }

    func testSupersededCallbackCannotFinishReplacementLogin() async {
        let login = AuthLoginLifecycle(terminationGrace: 0.05, isConfigured: { true })
        let old = await stubbornChild(login)
        let staleCallback = old.terminationHandler
        let replacement = child("exec /bin/sleep 30")
        defer {
            login.cancel()
            if old.isRunning { kill(old.processIdentifier, SIGKILL) }
            if replacement.isRunning { kill(replacement.processIdentifier, SIGKILL) }
        }
        login.start(replacement)
        let oldStopped = await waitUntil { !old.isRunning }
        XCTAssertTrue(oldStopped)
        // Model a completion that was queued before start invalidated the old child.
        staleCallback?(old)
        await Task.yield()
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(login.process === replacement)
        XCTAssertTrue(login.loggingIn)
        XCTAssertEqual(login.message, "已在浏览器中打开授权页面…")
        XCTAssertTrue(replacement.isRunning)
    }

    func testOwnerReleaseAlsoStopsLogin() async {
        var login: AuthLoginLifecycle? = AuthLoginLifecycle(terminationGrace: 0.05, isConfigured: { false })
        let process = await stubbornChild(login!)
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        weak var owner = login
        login = nil
        XCTAssertNil(owner)
        let stopped = await waitUntil { !process.isRunning }
        XCTAssertTrue(stopped)
    }

    func testNormalCompletionRefreshesConfiguredState() async {
        var configured = false
        let login = AuthLoginLifecycle(isConfigured: { configured })
        configured = true
        login.start(child("exit 0"))
        let completed = await waitUntil { !login.loggingIn }
        XCTAssertTrue(completed)
        XCTAssertNil(login.process)
        XCTAssertTrue(login.loggedIn)
        XCTAssertEqual(login.message, "登录成功")
    }

    func testLaunchFailureClearsRetainedProcess() {
        let login = AuthLoginLifecycle(isConfigured: { false })
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/nonexistent/dict-auth-audit")
        login.start(process)
        XCTAssertNil(login.process)
        XCTAssertFalse(login.loggingIn)
        XCTAssertNotNil(login.message)
        XCTAssertNil(process.terminationHandler)
    }
}
