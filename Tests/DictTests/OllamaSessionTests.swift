import XCTest
@testable import Dict

final class OllamaSessionTests: XCTestCase {
    func testNormalModeUsesSharedSession() {
        // Configured LAN/remote servers retain the system's proxy and authentication behavior.
        XCTAssertTrue(Ollama.session(strictlyLocal: false) === URLSession.shared)
    }

    func testStrictModeUsesAnIsolatedSession() {
        let session = Ollama.session(strictlyLocal: true)
        XCTAssertFalse(session === URLSession.shared)
        XCTAssertTrue(session === Ollama.session(strictlyLocal: true))
        let configuration = session.configuration
        XCTAssertEqual(configuration.connectionProxyDictionary?.count, 0)
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertNil(configuration.urlCredentialStorage)
        // Ephemeral sessions may retain an in-memory cache, but never persist responses to disk.
        XCTAssertEqual(configuration.urlCache?.diskCapacity ?? 0, 0)
    }

    func testStrictSessionRefusesRedirects() throws {
        let session = Ollama.session(strictlyLocal: true)
        let delegate = try XCTUnwrap(session.delegate as? URLSessionTaskDelegate)
        let origin = URL(string: "http://127.0.0.1:11434/api/chat")!
        let redirected = URLRequest(url: URL(string: "https://example.com/api/chat")!)
        let response = try XCTUnwrap(HTTPURLResponse(url: origin, statusCode: 307,
                                                   httpVersion: nil, headerFields: nil))
        let task = session.dataTask(with: origin)
        defer { task.cancel() }
        var called = false
        delegate.urlSession?(session, task: task, willPerformHTTPRedirection: response,
                             newRequest: redirected) { request in
            called = true
            XCTAssertNil(request, "Neither verification nor private chat may follow a redirect")
        }
        XCTAssertTrue(called)
    }

    func testModelListVerificationRejectsBadResponsesWithoutExposingBody() throws {
        let url = URL(string: "http://127.0.0.1:11434/api/tags")!
        let ok = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        let bad = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil))
        for (body, response) in [("private invalid", ok), ("{}", ok), (#"{"models":[]}"#, bad)] {
            XCTAssertThrowsError(try Ollama.verifiedTags(Data(body.utf8), response: response)) { error in
                XCTAssertTrue(error.localizedDescription.contains("模型列表"))
                XCTAssertFalse(error.localizedDescription.contains("private invalid"))
            }
        }
        XCTAssertTrue(try Ollama.verifiedTags(Data(#"{"models":[]}"#.utf8), response: ok).isEmpty)
    }

    func testStrictModelEvidenceRejectsConflictingAliases() {
        XCTAssertFalse(Ollama.verifiedLocalModel("test", in: [
            ["name": "test"],
            ["name": "test:latest", "remote_model": "test"],
        ]))
        XCTAssertFalse(Ollama.verifiedLocalModel("test", in: [
            ["name": "test", "remote_host": NSNull()],
        ]))
    }
}
