import Foundation
import Testing
@testable import Dict

struct HighSeverityBugFixTests {
    @Test func appleDBOpenFailureDoesNotDoubleFree() {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("dict-missing-\(UUID().uuidString)/nope.sqlite").path
        #expect(throws: AppleDictError.self) {
            _ = try AppleDB(path: missing, readOnly: true)
        }
    }

    @Test func codeProseMasksFullCredentialsWithoutLeakingTail() {
        let samples = [
            "token = " + "sk-" + "live-secretkeyonlyletters end",
            "token = " + "ghp_" + "abcdefghijklmnopqrst end",
            "token = " + "xoxb-" + "1234-5678 end",
            "token = " + "AKIA" + "ABCDEFGHIJKLMNOP end",
            "token = " + "AIza" + "SyAbCdEfGhIjKlMnOpQrStUvWxYz end",
        ]
        for sample in samples {
            let (masked, ranges) = CodeProse.maskingCredentials(sample)
            #expect(!ranges.isEmpty, "Expected credential match in: \(sample)")
            #expect(masked.hasPrefix("token = •"), "Expected masked prefix in: \(masked)")
            #expect(masked.hasSuffix("• end"), "Leaked credential tail in: \(masked)")
        }
    }

    @Test func claudeCodeParseIgnoresPrimitiveStructuredOutput() throws {
        for value in [#"{"type":"result","structured_output":"plain string"}"#,
                      #"{"type":"result","structured_output":42}"#,
                      #"{"type":"result","structured_output":true}"#] {
            let event = try ClaudeCode.parse(value)
            guard case let .finished(data)? = event else {
                Issue.record("Expected .finished for \(value)")
                return
            }
            #expect(data == nil)
        }
    }

    @Test func sensesCrossReferenceHandlesPrimitivesSafely() {
        #expect(MWSenses.crossReference(in: 42) == nil)
        #expect(MWSenses.crossReference(in: true) == nil)
        #expect(MWSenses.crossReference(in: NSNull()) == nil)
        #expect(MWSenses.crossReference(in: "{dx}see {dxt|ice:1||}{/dx}") == "ice")
        #expect(MWSenses.crossReference(in: ["{dx}see {dxt|fire:2||}{/dx}"]) == "fire")
    }

    @Test @MainActor func kokoroInstallerCancelKillsChildProcessGroup() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dict-kokoro-cancel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let pidFile = root.appendingPathComponent("child.pid")
        let script = root.appendingPathComponent("install.sh")
        let body = """
        #!/bin/zsh
        sleep 30 &
        echo $! > "\(pidFile.path)"
        wait
        """
        try body.write(to: script, atomically: true, encoding: .utf8)

        let kokoro = KokoroSpeech(directory: root.appendingPathComponent("Kokoro"))
        let installer = KokoroInstaller(kokoro: kokoro, script: script)
        installer.install()

        // Wait until the script records its child's PID.
        var childPID: pid_t?
        for _ in 0..<60 {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = pid_t(text) {
                childPID = parsed
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let spawnedChild = try #require(childPID)
        #expect(kill(spawnedChild, 0) == 0)

        installer.cancel()

        // Wait for installer to return to idle and verify the grandchild process was terminated too.
        for _ in 0..<60 where installer.state != .idle {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(installer.state == .idle)
        var alive = true
        for _ in 0..<20 {
            if kill(spawnedChild, 0) != 0 { alive = false; break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(!alive, "Grandchild process \(spawnedChild) should not survive KokoroInstaller.cancel()")
    }

    @Test @MainActor func kokoroInstallerCancelEscalatesToSigkillForStubbornChild() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dict-kokoro-sigkill-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let pidFile = root.appendingPathComponent("stubborn.pid")
        let script = root.appendingPathComponent("install.sh")
        let body = """
        #!/bin/zsh
        /bin/zsh -c 'trap "" TERM; echo $$ > "\(pidFile.path)"; sleep 30' &
        wait
        """
        try body.write(to: script, atomically: true, encoding: .utf8)

        let kokoro = KokoroSpeech(directory: root.appendingPathComponent("Kokoro"))
        let installer = KokoroInstaller(kokoro: kokoro, script: script)
        installer.install()

        var childPID: pid_t?
        for _ in 0..<60 {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = pid_t(text) {
                childPID = parsed
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let stubborn = try #require(childPID)
        #expect(kill(stubborn, 0) == 0)

        installer.cancel()

        for _ in 0..<80 where installer.state != .idle {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(installer.state == .idle)
        #expect(kill(stubborn, 0) != 0, "Child ignoring SIGTERM must be killed by SIGKILL escalation before idle")
    }

    @Test func hoverWordRangePreservesNFDCombiningMarks() {
        let nfd = "re\u{0301}sume\u{0301} here" as NSString
        // Index 2 is the combining acute accent after 'e'; it must stay inside the whole word.
        let range = HoverReader.wordRange(at: 2, in: nfd)
        #expect(range != nil)
        if let range {
            #expect(nfd.substring(with: range) == "re\u{0301}sume\u{0301}")
        }
    }

    @Test func phraseFinderSpellingsIncludesIntermediateBaseForms() {
        let tokens = [
            Token(text: "saw", range: NSRange(location: 0, length: 3), forms: ["saw", "see", "saw"], isVerb: true),
            Token(text: "through", range: NSRange(location: 4, length: 7), forms: ["through"], isVerb: false),
        ]
        let spellings = PhraseFinder.spellings(tokens)
        #expect(spellings.contains("see through"))
        #expect(spellings.contains("saw through"))
    }

    @Test func wholeWordOccurrencesHandlesCJKAndMixedScript() {
        let mixed = "使用API进行调用" as NSString
        let apiHits = ContextCapture.wholeWordOccurrences(of: "API", in: mixed)
        #expect(apiHits.count == 1)
        #expect(mixed.substring(with: apiHits[0]) == "API")

        let cjk = "调用接口完成" as NSString
        let cjkHits = ContextCapture.wholeWordOccurrences(of: "接口", in: cjk)
        #expect(cjkHits.count == 1)
        #expect(cjk.substring(with: cjkHits[0]) == "接口")

        let english = "category" as NSString
        #expect(ContextCapture.wholeWordOccurrences(of: "cat", in: english).isEmpty)
    }

    @Test func gluedEdgesDetectsAstralEmojiListMarker() {
        let outer = "first item🔹Second item"
        let edges = ContextCapture.gluedEdges(of: "Second item", in: outer, at: nil)
        #expect(edges.start != nil)
    }

    @Test func sentenceWordsPreservesCombiningMarksAfterApostrophe() {
        let words = SentenceWords.words(in: "coup d'e\u{0301}tat")
        #expect(words.map(\.text) == ["coup", "d'e\u{0301}tat"])
    }

    @Test @MainActor func historyStoreSkipsFullTableReadsWhenUnchanged() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dict-history-opt-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("history.sqlite")
        let store = HistoryStore(url: file)
        let initialReads = store.rowReads
        let id = try #require(store.begin(query: "example", sentence: nil))
        let snap1 = LookupSnapshot(headword: "example", explanation: "例子")
        let snap2 = LookupSnapshot(headword: "example", explanation: "例子（更新）")
        store.update(id, with: snap1)
        store.update(id, with: snap2)
        #expect(store.rowReads == initialReads)
    }

    @Test func hoverPageWordDisambiguatesOverlappingContainingBounds() throws {
        // First word wraps across two lines so its bounding box contains the pointer,
        // while the second word sits right under the pointer on the second line.
        let run = "wrapped target later"
        let point = CGPoint(x: 50, y: 28)
        var boxedWords: [String] = []
        let hit = HoverReader.pageWord(at: point, in: [run], isWord: { _ in true }, box: { _, range in
            let w = (run as NSString).substring(with: range)
            boxedWords.append(w)
            switch w {
            case "wrapped": return CGRect(x: 0, y: 0, width: 200, height: 40)   // center (100, 20)
            case "target":  return CGRect(x: 30, y: 20, width: 40, height: 16)  // center (50, 28) — exact hit
            case "later":   return CGRect(x: 0, y: 44, width: 50, height: 16)   // next line below point
            default: return nil
            }
        }, timeLeft: { true })
        let found = try #require(hit)
        #expect((run as NSString).substring(with: found.word) == "target")
    }
}
