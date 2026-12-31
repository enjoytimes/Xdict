import Foundation
import Testing
@testable import Dict

/// Engine failures that must end in an error (so the lookup can fall back), never in a hang or a quietly short answer.
struct AuditEngineTests {
    private struct TestTimedOut: Error {}

    private func script(_ body: String) throws -> String {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("dict-audit-\(UUID().uuidString).sh").path
        try ("#!/bin/sh\n" + body).write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    /// An `ant` that ignores SIGTERM and leaves a child holding its output open still ends the token wait.
    @Test func aStuckTokenRefreshFailsInsteadOfHanging() async throws {
        // Started late enough that the trap is set before the stop comes: a new script's first launch can be slow.
        let fake = try script("trap '' TERM\nsleep 15 &\nsleep 15\n")
        defer { try? FileManager.default.removeItem(atPath: fake) }
        let started = Date()
        await #expect(throws: Claude.ClaudeError.self) {
            _ = try await Deadline.value(within: 10, timeout: TestTimedOut()) {
                try await Claude.fetchToken(executable: fake, timeout: 2)
            }
        }
        #expect(Date().timeIntervalSince(started) < 8)
    }

    /// A CLI stuck before reading its message (an update prompt) can't take a message bigger than the pipe holds;
    /// the response limit still ends the lookup.
    @Test func aCLIThatNeverReadsALargeMessageStillTimesOut() async throws {
        let fake = try script("exec sleep 30\n")
        defer { try? FileManager.default.removeItem(atPath: fake) }
        let message = String(repeating: "x", count: 1_000_000)
        let started = Date()
        await #expect(throws: ClaudeCode.ClaudeCodeError.self) {
            _ = try await Deadline.value(within: 8, timeout: TestTimedOut()) {
                for try await _ in ClaudeCode.events(system: "s", user: { message }, extraArguments: [], executable: fake,
                                                     responseTimeout: 0.5) {}
            }
        }
        #expect(Date().timeIntervalSince(started) < 7)
    }

    /// A CLI that prints a long banner before it reads its message (an update notice) isn't left waiting on its full
    /// output while Dict waits on its full input: the answer comes, well before the response limit.
    @Test func aCLITalkingBeforeItReadsStillGetsItsMessage() async throws {
        let fake = try script("""
        head -c 300000 /dev/zero | tr '\\0' 'x'; echo
        cat >/dev/null
        echo '{"type":"result","is_error":false,"result":"ok"}'
        """)
        defer { try? FileManager.default.removeItem(atPath: fake) }
        let message = String(repeating: "x", count: 1_000_000)
        let started = Date()
        var finished = false
        _ = try await Deadline.value(within: 8, timeout: TestTimedOut()) {
            for try await event in ClaudeCode.events(system: "s", user: { message }, extraArguments: [], executable: fake,
                                                     responseTimeout: 6) {
                if case .finished = event { finished = true }
            }
        }
        #expect(finished && Date().timeIntervalSince(started) < 4)
    }

    /// An npm-installed `codex` is a `#!/usr/bin/env node` launcher: node, installed beside it, must be on PATH.
    @Test func theChildPathReachesWhereTheCLIsAreInstalled() {
        let path = (ClaudeCode.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for directory in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"] {
            #expect(path.contains(directory), "\(directory)")
        }
    }

    /// A lookup that gave up on its turn (timeout, cancellation) leaves nothing waiting on it forever.
    @Test func releasingATurnEndsItsWait() async throws {
        let connection = try CodexAppServer.Connection(executable: "/bin/sleep", arguments: ["10"])
        defer { connection.stop() }
        let turn = CodexAppServer.Turn(timing: LookupTiming("released"), onSnapshot: { _ in })
        connection.register("thread", turn: turn)
        connection.release("thread", turn: turn)
        await #expect(throws: CodexAppServer.ServerError.self) {
            _ = try await Deadline.value(within: 2, timeout: TestTimedOut()) { try await turn.value() }
        }
    }

    /// Ollama lists cloud models (`remote_host`) beside its own; Dict's local model must run on this Mac.
    @Test func cloudModelsAreNotOfferedAsLocal() {
        let tags: [[String: Any]] = [
            ["name": "qwen3:8b"],
            ["name": "gpt-oss:120b-cloud", "remote_host": "https://ollama.com:443", "remote_model": "gpt-oss:120b"],
        ]
        #expect(Ollama.localModels(tags) == ["qwen3:8b"])
        // One chosen before cloud models were left out is still refused when asked.
        #expect(Ollama.runsInCloud("gpt-oss:120b-cloud", in: tags))
        #expect(!Ollama.runsInCloud("qwen3:8b", in: tags) && !Ollama.runsInCloud("unknown", in: tags))
    }

    @Test func aMalformedOllamaLineFails() throws {
        #expect(try Ollama.read("").text == nil)
        #expect(throws: (any Error).self) { try Ollama.read(#"{"message":{"content":"河"#) }
        let chunk = try Ollama.read(#"{"message":{"content":"河岸"},"done":false}"#)
        #expect(chunk.text == "河岸" && !chunk.done)
    }

    @Test func anOllamaReplyCutAtTheLengthLimitFails() throws {
        #expect(throws: StreamParser.Failure.length) {
            try Ollama.read(#"{"message":{"content":""},"done":true,"done_reason":"length"}"#)
        }
        #expect(try Ollama.read(#"{"message":{"content":""},"done":true,"done_reason":"stop"}"#).done)
    }

    /// The sense choice's message is JSON: cut for a small model, it stays one object with the sentence and word.
    @Test func anOversizedJSONRequestStaysValidJSON() throws {
        let sentence = "We sat on the bank of the river and watched the boats go by."
        let context = SentenceContext(sentence: sentence, target: (sentence as NSString).range(of: "bank"), complete: true)
        let senses = (1...20).map { i in
            Sense(id: "\(i)", source: "MW Learner's", headword: "bank", partOfSpeech: "noun",
                  text: "sense \(i) " + String(repeating: "word ", count: 58), example: nil, labels: [], isPhrase: false)
        }
        let user = SenseSelection.request(context: context, candidates: senses).user
        #expect(user.count > 3000)
        let fitted = Prompts.fitted(user, limit: 3000)
        #expect(fitted.count <= 3000)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(fitted.utf8)) as? [String: Any])
        #expect(object["sentence"] as? String == sentence)
        #expect(object["selected"] as? String == "bank")
        let candidates = try #require(object["candidates"] as? [[String: Any]])
        #expect(!candidates.isEmpty && candidates.count < 20)
        #expect(candidates.map { $0["n"] as? Int } == (1...candidates.count).map { $0 })

        // A long sentence at the halved limit: still an object, still naming the word.
        let long = String(repeating: "The river bank was quiet. ", count: 40)
        let longContext = SentenceContext(sentence: long, target: (long as NSString).range(of: "bank"), complete: true)
        let small = Prompts.fitted(SenseSelection.request(context: longContext, candidates: senses).user, limit: 1500)
        #expect(small.count <= 1500)
        let smallObject = try #require(try JSONSerialization.jsonObject(with: Data(small.utf8)) as? [String: Any])
        #expect(smallObject["selected"] as? String == "bank")
        // A whole sentence under the request's own 1000-character window, cut only to fit: the model is told it is
        // no longer whole.
        let whole = String(repeating: "The river bank was quiet. ", count: 34)
        let wholeContext = SentenceContext(sentence: whole, target: (whole as NSString).range(of: "bank"), complete: true)
        let cut = Prompts.fitted(SenseSelection.request(context: wholeContext, candidates: senses).user, limit: 1500)
        let cutObject = try #require(try JSONSerialization.jsonObject(with: Data(cut.utf8)) as? [String: Any])
        #expect((cutObject["sentence"] as? String).map { $0.count < whole.count } == true)
        #expect(cutObject["sentence_complete"] as? Bool == false)
        // Only candidates went from the short one: still whole.
        #expect(object["sentence_complete"] as? Bool == true)
    }

    @Test func aTextDeltaWithoutItsTextIsUnreadable() {
        var parser = StreamParser(kind: .anthropic)
        #expect(throws: StreamParser.Failure.unreadable) {
            _ = try parser.feed(#"data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta"}}"#)
        }
    }
}
