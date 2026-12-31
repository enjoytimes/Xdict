import XCTest
@testable import Dict

@MainActor
final class OfflineRoutingTests: XCTestCase {
    private func transports(_ calls: NSMutableArray, offline: Bool, failLocal: Bool = false) -> ModelTransports {
        ModelTransports(isAvailable: { _ in true }, stream: { engine, _, _ in
            calls.add(engine.rawValue)
            return AsyncThrowingStream { $0.yield("online"); $0.finish() }
        }, structured: { engine, _, _, _ in
            calls.add(engine.rawValue)
            return ["answer": "online"]
        }, local: { _, _, _, _ in
            calls.add("normalLocal")
            return AsyncThrowingStream { $0.yield("{}"); $0.finish() }
        }, isOffline: { offline }, offlineLocal: { _, _, _, format in
            calls.add("offlineLocal")
            return AsyncThrowingStream {
                if failLocal { $0.finish(throwing: URLError(.cannotConnectToHost)) }
                else { $0.yield(format == nil ? "offline" : "{\"answer\":\"offline\"}"); $0.finish() }
            }
        })
    }

    func testOfflineBypassesAllEnabledRemoteEngines() async throws {
        let calls = NSMutableArray()
        var text = ""
        try await Explainer.run(system: "s", user: "private", localModel: "test", engines: [.codex, .claudeCode],
                                transports: transports(calls, offline: true), onEngine: { _ in }, onNote: { _ in }, onChunk: { text += $0 })
        XCTAssertEqual(calls as? [String], ["offlineLocal"])
        XCTAssertEqual(text, "offline")
    }

    func testStructuredOfflineOverridesDisabledLocalAndNeverFallsBackRemote() async throws {
        let calls = NSMutableArray()
        let object = try await Explainer.structured(system: "s", user: "private", schema: [:], localModel: "test",
                                                    engines: [.codex], transports: transports(calls, offline: true),
                                                    onEngine: { _ in }, onNote: { _ in })
        XCTAssertEqual(object["answer"] as? String, "offline")
        XCTAssertEqual(calls as? [String], ["offlineLocal"])
        calls.removeAllObjects()
        do {
            _ = try await Explainer.structured(system: "s", user: "private", schema: [:], localModel: "test",
                                               engines: [.codex], transports: transports(calls, offline: true, failLocal: true),
                                               onEngine: { _ in }, onNote: { _ in })
            XCTFail("Must fail locally")
        } catch { XCTAssertEqual(calls as? [String], ["offlineLocal"]) }
    }

    func testOnlineOrderRemainsUnchanged() async throws {
        let calls = NSMutableArray()
        try await Explainer.run(system: "s", user: "u", localModel: "test", engines: [.codex, .claudeCode],
                                transports: transports(calls, offline: false), onEngine: { _ in }, onNote: { _ in }, onChunk: { _ in })
        XCTAssertEqual(calls as? [String], ["codex"])
    }

    func testOnlineFailureKeepsConfiguredFallbackOrder() async throws {
        let calls = NSMutableArray()
        var transport = transports(calls, offline: false)
        transport.stream = { engine, _, _ in
            calls.add(engine.rawValue)
            return AsyncThrowingStream {
                if engine == .codex { $0.finish(throwing: URLError(.timedOut)) }
                else { $0.yield("ok"); $0.finish() }
            }
        }
        try await Explainer.run(system: "s", user: "u", localModel: "test", engines: [.codex, .claudeCode],
                                transports: transport, onEngine: { _ in }, onNote: { _ in }, onChunk: { _ in })
        XCTAssertEqual(calls as? [String], ["codex", "claudeCode"])
    }

    func testRouteIsFreshForEachRequest() async throws {
        let calls = NSMutableArray()
        var transport = transports(calls, offline: false)
        var observations = 0
        transport.isOffline = { observations += 1; return observations == 1 }
        for _ in 0..<2 {
            try await Explainer.run(system: "s", user: "u", localModel: "test", engines: [.codex],
                                    transports: transport, onEngine: { _ in }, onNote: { _ in }, onChunk: { _ in })
        }
        XCTAssertEqual(calls as? [String], ["offlineLocal", "codex"])
    }

    func testLoopbackAllowlist() throws {
        XCTAssertEqual(try Ollama.loopbackURL(URL(string: "http://localhost:11434")!).host, "127.0.0.1")
        for address in ["http://127.0.0.1:11434", "http://[::1]:11434"] {
            XCTAssertNoThrow(try Ollama.loopbackURL(URL(string: address)!))
        }
        for address in ["http://192.168.1.2:11434", "http://localhost.example", "http://127.1:11434", "http://user@localhost:11434", "http://localhost:11434?host=remote", "ftp://localhost"] {
            XCTAssertThrowsError(try Ollama.loopbackURL(URL(string: address)!))
        }
    }

    func testInstalledLocalModelEvidenceIsRequired() {
        XCTAssertFalse(Ollama.verifiedLocalModel("test", in: []))
        XCTAssertTrue(Ollama.verifiedLocalModel("test", in: [["name": "test:latest"]]))
        XCTAssertFalse(Ollama.verifiedLocalModel("test", in: [["name": "test:latest", "remote_host": "https://ollama.com"]]))
        XCTAssertFalse(Ollama.verifiedLocalModel("test", in: [["name": "test:latest", "remote_model": "test"]]))
        XCTAssertFalse(Ollama.verifiedLocalModel("test:other", in: [["name": "test:latest"]]))
    }
}
