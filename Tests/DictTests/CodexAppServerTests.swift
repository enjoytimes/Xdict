import Foundation
import Testing
@testable import Dict

struct StructuredPreviewTests {
    @Test func onlyCompleteTopLevelFieldsAppear() {
        #expect(StructuredPreview.fields(in: #"{"meaning_zh":"河岸","sentence_zh":"我们"#).meaning == "河岸")
        #expect(StructuredPreview.fields(in: #"{"meaning_zh":"河岸","sentence_zh":"我们"#).sentence.isEmpty)
        #expect(StructuredPreview.fields(in: #"{"meaning_zh":"河岸","sentence_zh":"我们坐在河岸边。"}"#).sentence == "我们坐在河岸边。")
        #expect(StructuredPreview.fields(in: #"{"status":"matched","chosen":2,"meaning_zh":"河岸","sentence_zh":""#).meaning == "河岸")
        #expect(StructuredPreview.fields(in: #"{"meaning_zh":"bank"}"#).isEmpty)
        #expect(StructuredPreview.fields(in: #"{"nested":{"meaning_zh":"河岸"}}"#).isEmpty)
        #expect(StructuredPreview.fields(in: #"prefix {"meaning_zh":"河岸"}"#).isEmpty)
        #expect(StructuredPreview.fields(in: #"{"meaning_zh":"河岸","meaning_zh":"别的"}"#).isEmpty)
    }

    @Test func escapedStringsAndUnicodeAreDecodedSafely() {
        #expect(StructuredPreview.fields(in: #"{"meaning_zh":"河岸；\"岸边\"","sentence_zh":"我们\n坐着。"}"#) ==
                StructuredPreview.Fields(meaning: "河岸；\"岸边\"", sentence: "我们\n坐着。"))
        #expect(StructuredPreview.fields(in: #"{"meaning_zh":"\u6cb3\u5cb8"}"#).meaning == "河岸")
        #expect(StructuredPreview.fields(in: #"{"meaning_zh":"\u6cb3\u5c"#).isEmpty)
        #expect(StructuredPreview.fields(in: #"{"meaning_zh":"河岸\\"#).isEmpty)
        #expect(StructuredPreview.fields(in: #"{"meaning_zh":"河岸","chosen":wat,"#).isEmpty)
        #expect(StructuredPreview.fields(in: #"{"meaning_zh":"河岸","chosen":1"#).meaning == "河岸")
    }
}

struct CodexAppServerTests {
    private func fakeServer(mode: String = "normal") throws -> (CodexAppServer, URL) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dict-rpc-\(UUID().uuidString).py")
        try #"""
        import json,sys,threading,time
        lock=threading.Lock(); count=0; cancelled=set()
        def emit(o):
            with lock: print(json.dumps(o,ensure_ascii=False),flush=True)
        def notif(method,params): emit({'method':method,'params':params})
        def work(thread,turn,word):
            text=json.dumps({'status':'matched','chosen':2,'meaning_zh':'河岸','sentence_zh':'我们坐在河岸边。'},ensure_ascii=False,separators=(',',':'))
            at=text.index(',"sentence_zh"')+1
            notif('item/started',{'threadId':thread,'turnId':turn,'item':{'type':'agentMessage','id':turn+'-message','phase':'final_answer'}})
            notif('item/agentMessage/delta',{'threadId':thread,'turnId':turn,'itemId':turn+'-message','delta':text[:at]})
            time.sleep(0.5 if word=='slow' else 0.05)
            if turn in cancelled: return
            notif('item/agentMessage/delta',{'threadId':thread,'turnId':turn,'itemId':turn+'-message','delta':text[at:]})
            notif('item/completed',{'threadId':thread,'turnId':turn,'item':{'type':'agentMessage','id':turn+'-message','text':text,'phase':'final_answer'}})
            notif('turn/completed',{'threadId':thread,'turn':{'id':turn,'status':'failed' if word=='fail' else 'completed','error':{'message':'limit reached'} if word=='fail' else None}})
        for line in sys.stdin:
            o=json.loads(line); method=o.get('method'); p=o.get('params',{}); result={}
            with open(sys.argv[1],'a') as log: log.write(json.dumps(o)+'\n')
            if method is None: continue
            if 'id' not in o: continue
            if method==sys.argv[2]:
                emit({'id':o['id'],'error':{'code':-32601,'message':'PRIVATE /tmp/secret token prompt'}})
                continue
            if method=='initialize': emit({'id':'server-probe','method':'item/commandExecution/requestApproval','params':{}})
            elif method=='config/read': result={'config':{'mcp_servers':{'inherited':{'enabled':True}}},'layers':[]}
            elif method=='thread/start':
                assert p['ephemeral'] and p['sandbox']=='read-only' and p['allowProviderModelFallback']==False
                assert p['config']['mcp_servers']['inherited']['enabled']==False
                assert p['developerInstructions']=='' and p['baseInstructions']=='system'
                count+=1; result={'thread':{'id':'thread-'+str(count),'ephemeral':True},'model':p['model'],'instructionSources':['/private/secret'] if sys.argv[2]=='instructions' else []}
            elif method=='turn/start':
                thread=p['threadId'];turn='turn-'+thread
                result={'turn':{'id':turn,'status':'inProgress'}}
                word=p['input'][0]['text']
                if word=='stalled-ack':
                    notif('turn/started',{'threadId':thread,'turn':{'id':turn,'status':'inProgress'}})
                    continue
                if word=='late-ack':
                    def reply_later(request_id=o['id'],payload=result):
                        time.sleep(0.2); emit({'id':request_id,'result':payload})
                    threading.Thread(target=reply_later,daemon=True).start()
                    continue
                emit({'id':o['id'],'result':result})
                notif('turn/started',{'threadId':thread,'turn':{'id':turn,'status':'inProgress'}})
                threading.Thread(target=work,args=(thread,turn,p['input'][0]['text']),daemon=True).start()
                continue
            elif method=='turn/interrupt': cancelled.add(p['turnId'])
            emit({'id':o['id'],'result':result})
        """#.write(to: file, atomically: true, encoding: .utf8)
        return (CodexAppServer(executable: "/usr/bin/python3", arguments: [file.path, file.appendingPathExtension("requests").path, mode]), file)
    }

    private func answer(_ server: CodexAppServer, word: String = "fast", timing: LookupTiming = LookupTiming("fake")) async throws -> [String] {
        var output: [String] = []
        for try await text in server.stream(system: "system", user: { word }, schema: SenseSelection.schema,
                                             model: "chosen-model", effort: "low", timing: timing) { output.append(text) }
        return output
    }

    @Test(arguments: [
        ("initialize", LookupTiming.Reason.initializeRejected),
        ("config/read", .configRejected),
        ("thread/start", .threadRejected),
        ("turn/start", .rpcRejected)
    ])
    func rejectionRecordsSafeReason(method: String, reason: LookupTiming.Reason) async throws {
        let (server, file) = try fakeServer(mode: method)
        let log = file.appendingPathExtension("requests")
        defer { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: log) }
        let timing = LookupTiming("context")
        do {
            _ = try await answer(server, timing: timing)
            Issue.record("Expected the server to reject the request")
        } catch {
            #expect(String(describing: error).contains(reason.rawValue))
            #expect(!error.localizedDescription.contains("PRIVATE"))
            #expect(!error.localizedDescription.contains("secret"))
            #expect(!String(describing: error).contains("PRIVATE"))
            #expect(!String(describing: error).contains("secret"))
        }
        #expect(timing.summary.contains("reason=\(reason.rawValue)"))
        #expect(!timing.summary.contains("PRIVATE"))
        #expect(!timing.summary.contains("secret"))
        await server.shutdown()
    }

    @Test(arguments: ["stalled-ack", "late-ack"])
    func cancellationDuringTurnStartReturnsPromptlyAndInterruptsTheTurn(word: String) async throws {
        let (server, file) = try fakeServer()
        let log = file.appendingPathExtension("requests")
        defer { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: log) }
        _ = try await answer(server)
        func requests() -> [[String: Any]] {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
                (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
            }
        }
        let task = Task { try await answer(server, word: word) }
        #expect(await eventually {
            requests().contains { ($0["method"] as? String) == "turn/start" &&
                (($0["params"] as? [String: Any])?["input"] as? [[String: Any]])?.first?["text"] as? String == word }
        })
        let start = ProcessInfo.processInfo.systemUptime
        task.cancel()
        _ = try? await task.value
        #expect(ProcessInfo.processInfo.systemUptime - start < 0.3)
        #expect(await eventually {
            requests().contains { ($0["method"] as? String) == "turn/interrupt" &&
                ($0["params"] as? [String: Any])?["turnId"] as? String == "turn-thread-2" }
        })
        _ = try await answer(server)
        await server.shutdown()
    }

    @Test func finalAnswerWinsOverLatePartialAndLegacyMessages() async throws {
        var snapshots: [String] = []
        let turn = CodexAppServer.Turn(timing: LookupTiming("phases"), onSnapshot: { snapshots.append($0) })
        func item(_ method: String, _ id: String, _ phase: String?, _ text: String = "") {
            var value: [String: Any] = ["type": "agentMessage", "id": id, "text": text]
            if let phase { value["phase"] = phase }
            turn.receive(method, ["item": value])
        }
        item("item/started", "partial", "partial_answer")
        item("item/started", "old", nil)
        item("item/started", "final", "final_answer")
        turn.receive("item/agentMessage/delta", ["itemId": "final", "delta": #"{"meaning_zh":"河岸"}"#])
        item("item/completed", "partial", "partial_answer", "unfinished answer")
        item("item/completed", "old", nil, "legacy narration")
        item("item/completed", "final", "final_answer", #"{"meaning_zh":"河岸"}"#)
        turn.receive("turn/completed", ["turn": ["id": "turn", "status": "completed"]])
        let result = try await turn.value()
        #expect(result == #"{"meaning_zh":"河岸"}"#)
        #expect(snapshots.allSatisfy { $0 == result })
    }

    @Test func aPreviousFinalMessagesLateCompletionCannotReplaceTheNewFinal() async throws {
        let turn = CodexAppServer.Turn(timing: LookupTiming("final-order"), onSnapshot: { _ in })
        for id in ["first", "second"] {
            turn.receive("item/started", ["item": ["type": "agentMessage", "id": id, "phase": "final_answer"]])
            turn.receive("item/agentMessage/delta", ["itemId": id, "delta": id])
        }
        turn.receive("item/completed", ["item": ["type": "agentMessage", "id": "first", "phase": "final_answer", "text": "first"]])
        turn.receive("turn/completed", ["turn": ["status": "completed"]])
        #expect(try await turn.value() == "second")
    }

    @Test func nullPhaseStillWorksForLegacyModels() async throws {
        let turn = CodexAppServer.Turn(timing: LookupTiming("legacy"), onSnapshot: { _ in })
        turn.receive("item/completed", ["item": ["id": "legacy", "type": "agentMessage", "text": "answer"]])
        turn.receive("turn/completed", ["turn": ["status": "completed"]])
        #expect(try await turn.value() == "answer")
    }

    @Test func fieldsArriveBeforeCompletionAndTheProcessIsReused() async throws {
        let (server, file) = try fakeServer()
        defer { try? FileManager.default.removeItem(at: file) }
        let first = LookupTiming("first"), second = LookupTiming("second")
        let text = try await answer(server, timing: first)
        #expect(text.count >= 2)
        #expect(StructuredPreview.fields(in: text[0]).meaning == "河岸")
        #expect(StructuredPreview.fields(in: text[0]).sentence.isEmpty)
        #expect(try JSONSerialization.jsonObject(with: Data(text.last!.utf8)) as? [String: Any] != nil)
        _ = try await answer(server, timing: second)
        #expect(first.milliseconds["processLaunched"] != nil)
        #expect(second.milliseconds["processLaunched"] == nil)
        #expect(second.milliseconds["serverReused"] != nil)
        let requests = try String(contentsOf: file.appendingPathExtension("requests"), encoding: .utf8)
            .split(separator: "\n").compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
        #expect(requests.contains { $0["id"] as? String == "server-probe" && ($0["error"] as? [String: Any])?["code"] as? Int == -32601 })
        await server.shutdown()
    }

    /// Two lookups in flight on one server: cancelling one leaves the other to finish, on the same process.
    @Test func cancellingOneLookupDoesNotCancelAnother() async throws {
        let (server, file) = try fakeServer()
        defer { try? FileManager.default.removeItem(at: file) }
        _ = try await answer(server)
        func lookup(started: Deadline.OneShot<Bool>, timing: LookupTiming) -> Task<[String], Error> {
            Task {
                var output: [String] = []
                for try await text in server.stream(system: "system", user: { "slow" }, schema: SenseSelection.schema,
                                                    model: "chosen-model", effort: "low", timing: timing) {
                    started.resume(.success(true))
                    output.append(text)
                }
                return output
            }
        }
        let startedA = Deadline.OneShot<Bool>(), startedB = Deadline.OneShot<Bool>()
        let timingB = LookupTiming("kept")
        let a = lookup(started: startedA, timing: LookupTiming("cancelled"))
        let b = lookup(started: startedB, timing: timingB)
        for started in [startedA, startedB] {
            _ = try await Deadline.value(within: 3, timeout: Codex.CodexError.failed("no delta")) {
                try await withCheckedThrowingContinuation { started.attach($0) }
            }
        }
        a.cancel()
        let kept = try await b.value
        #expect(kept.last?.contains("我们坐在河岸边") == true)
        #expect(timingB.milliseconds["serverReused"] != nil)
        _ = try? await a.value
        let after = LookupTiming("after")
        _ = try await answer(server, timing: after)
        #expect(after.milliseconds["serverReused"] != nil && after.milliseconds["processLaunched"] == nil)
        await server.shutdown()
    }

    @Test func completeLookingJsonDoesNotOverrideAFailedTurn() async throws {
        let (server, file) = try fakeServer()
        defer { try? FileManager.default.removeItem(at: file) }
        await #expect(throws: (any Error).self) { _ = try await answer(server, word: "fail") }
        _ = try await answer(server)
        await server.shutdown()
    }

    @Test func cancellationWhilePreparingInputReturnsPromptly() async throws {
        let (server, file) = try fakeServer()
        defer { try? FileManager.default.removeItem(at: file) }
        let first = try await answer(server)
        #expect(!first.isEmpty)
        let task = Task {
            for try await _ in server.stream(system: "system", user: {
                try await Task.sleep(nanoseconds: 10_000_000_000); return "slow"
            }, schema: SenseSelection.schema, model: "chosen-model", effort: "low", timing: LookupTiming("waiting")) {}
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        let start = Date()
        task.cancel()
        _ = try? await task.value
        #expect(Date().timeIntervalSince(start) < 0.3)
        _ = try await answer(server)
        await server.shutdown()
    }

    @Test func unsupportedServerFallsBackWithoutPreparingTwice() async throws {
        actor Counter { var calls = 0; func hit() { calls += 1 } }
        let counter = Counter()
        let server = CodexAppServer(executable: "/nonexistent/codex")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dict-exec-\(UUID().uuidString).sh")
        try "#!/bin/sh\ncat >/dev/null\necho '{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"{\\\"meaning_zh\\\":\\\"河岸\\\"}\"}}'\necho '{\"type\":\"turn.completed\"}'\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        defer { try? FileManager.default.removeItem(at: file) }
        let timing = LookupTiming("fallback")
        var text = ""
        for try await snapshot in Codex.snapshots(system: "system", user: { await counter.hit(); return "question" }, schema: SenseSelection.schema,
            model: "chosen-model", effort: "low", server: server, timing: timing, execExecutable: file.path) { text = snapshot }
        #expect(StructuredPreview.fields(in: text).meaning == "河岸")
        #expect(timing.milliseconds["execFallback"] != nil)
        #expect(await counter.calls == 1)
        await server.shutdown()
    }

    @Test func unexpectedInstructionsFallBackAndCooldownAvoidsAnotherHandshake() async throws {
        actor Counter { var calls = 0; func hit() { calls += 1 } }
        let counter = Counter()
        let (server, file) = try fakeServer(mode: "instructions")
        let log = file.appendingPathExtension("requests")
        let executable = FileManager.default.temporaryDirectory.appendingPathComponent("dict-exec-\(UUID().uuidString).sh")
        try "#!/bin/sh\ncat >/dev/null\necho '{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"{\\\"meaning_zh\\\":\\\"河岸\\\"}\"}}'\necho '{\"type\":\"turn.completed\"}'\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        defer { for url in [file, log, executable] { try? FileManager.default.removeItem(at: url) } }
        for index in 0..<2 {
            let timing = LookupTiming("context")
            var text = ""
            for try await snapshot in Codex.snapshots(system: "system", user: { await counter.hit(); return "question" },
                schema: SenseSelection.schema, model: "chosen-model", effort: "low", server: server,
                timing: timing, execExecutable: executable.path) { text = snapshot }
            #expect(StructuredPreview.fields(in: text).meaning == "河岸")
            #expect(timing.summary.contains("reason=unexpectedInstructions"))
            #expect(timing.summary.contains("path=execFallback"))
            #expect(timing.milliseconds["execProcessLaunched"] != nil)
            #expect(timing.milliseconds["execSent"] != nil)
            #expect(timing.summary.contains("path=serverCooldown") == (index == 1))
            #expect((timing.milliseconds["serverProcessLaunched"] != nil) == (index == 0))
            #expect(!timing.summary.contains("/private/secret"))
        }
        #expect(await counter.calls == 2)
        let requests = (try String(contentsOf: log, encoding: .utf8)).split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
        #expect(requests.filter { $0["method"] as? String == "thread/start" }.count == 1)
        #expect(!requests.contains { $0["method"] as? String == "turn/start" })
        await server.shutdown()
    }

    @Test func errorsDoNotExposeCodexOutput() throws {
        let secret = "/private/secret-token"
        do {
            _ = try Codex.parse(#"{"type":"turn.failed","error":{"message":"/private/secret-token"}}"#)
            Issue.record("Expected a failed turn")
        } catch { #expect(!error.localizedDescription.contains(secret)) }
        let command = Codex.command(system: "system", schema: nil)
        #expect(!command.failed(secret).localizedDescription.contains(secret))
        #expect(command.failed("超过 45 秒未完成").localizedDescription.contains("45"))
        #expect(CodexAppServer.ServerError.failed(.modelRerouted).localizedDescription.contains("更换了模型"))
        #expect(CodexAppServer.ServerError.failed(.emptyResult).localizedDescription.contains("没有返回完整结果"))
    }

    @Test func anExecAnswerDoesNotWaitForProcessShutdown() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dict-exec-finish-\(UUID().uuidString).py")
        try #"""
        #!/usr/bin/python3
        import json,sys,time
        sys.stdin.read()
        print(json.dumps({'type':'item.completed','item':{'type':'agent_message','text':'{"meaning_zh":"河岸"}'}}),flush=True)
        print(json.dumps({'type':'turn.completed'}),flush=True)
        time.sleep(2)
        """#.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        defer { try? FileManager.default.removeItem(at: file) }
        let start = ProcessInfo.processInfo.systemUptime
        let answer = try await Codex.structured(system: "system", user: { "question" }, schema: [:], executable: file.path)
        #expect(answer["meaning_zh"] as? String == "河岸")
        #expect(ProcessInfo.processInfo.systemUptime - start < 1)
    }

    @Test func aFailedSubmittedTurnDoesNotLaunchExec() async throws {
        let (server, file) = try fakeServer()
        defer { try? FileManager.default.removeItem(at: file) }
        let timing = LookupTiming("failed turn")
        await #expect(throws: (any Error).self) {
            for try await _ in Codex.snapshots(system: "system", user: { "fail" }, schema: SenseSelection.schema,
                model: "chosen-model", effort: "low", server: server, timing: timing, execExecutable: "/must-not-launch") {}
        }
        #expect(timing.milliseconds["execFallback"] == nil)
        await server.shutdown()
    }
}

@MainActor struct StructuredStreamTests {
    @Test func rejectedProvisionalResultIsClearedBeforeFallback() async throws {
        var previews: [String] = []
        var transports = ModelTransports(isAvailable: { _ in true }, stream: { _, _, _ in AsyncThrowingStream { $0.finish() } },
            structured: { _, _, _, _ in [:] },
            local: { _, _, _, _ in AsyncThrowingStream { $0.yield(#"{"meaning_zh":"正确"}"#); $0.finish() } })
        transports.structuredStream = { _, _, _, _ in AsyncThrowingStream {
            $0.yield(#"{"meaning_zh":"暂定"}"#); $0.finish(throwing: Codex.CodexError.failed("failed"))
        } }
        let result = try await Explainer.structured(system: "s", user: "u", schema: [:], localModel: "m", engines: [.codex, .local],
            transports: transports, onEngine: { _ in }, onNote: { _ in }, onPartial: { previews.append($0) })
        #expect(result["meaning_zh"] as? String == "正确")
        #expect(previews == [#"{"meaning_zh":"暂定"}"#, ""])
    }
}

/// Explicit opt-in using the suite name in swift test's --filter. Routine regression runs use the fake server.
struct CodexLatencyBenchmarks {
    @Test(.enabled(if: Codex.executablePath != nil && ProcessInfo.processInfo.arguments.contains(where: { $0.contains("CodexLatencyBenchmarks") })))
    func compareProductionPrompts() async throws {
        let server = CodexAppServer()
        let examples = [
            ("forbearance", "The debt service requirements are reduced in some other way (e.g. forbearance) and/or", "patient self-control", "refraining from enforcing a debt that is due"),
            ("bank", "We sat on the bank of the river.", "a financial institution", "the land alongside a river"),
            ("account", "Her account of the accident was detailed and accurate.", "money kept in a bank", "a written or spoken description of an event")
        ]
        for (word, sentence, a, b) in examples {
            let senses = [a, b].enumerated().map { Sense(id: "\($0.offset)", source: "MW Learner's", headword: word,
                partOfSpeech: "n.", text: $0.element, example: nil, labels: [], isPhrase: false) }
            let context = SentenceContext(sentence: sentence, target: (sentence as NSString).range(of: word), complete: true)
            let prompt = SenseSelection.request(context: context, candidates: senses)
            for backend in word == "bank" ? ["exec", "server"] : ["server", "exec"] {
                let timing = LookupTiming("BENCH \(backend) \(word)")
                let object: [String: Any]
                if backend == "exec" {
                    object = try await Codex.structured(system: prompt.system, user: { prompt.user }, schema: prompt.schema,
                        model: "gpt-6-luna", effort: "low", timing: timing)
                } else {
                    var text = ""
                    for try await snapshot in server.stream(system: prompt.system, user: { prompt.user }, schema: prompt.schema,
                        model: "gpt-6-luna", effort: "low", timing: timing) {
                        text = snapshot
                        if !StructuredPreview.fields(in: text).meaning.isEmpty { timing.mark("firstMeaning") }
                    }
                    object = try Explainer.jsonObject(text)
                }
                timing.mark("validated")
                timing.finish("complete")
                print("LATENCY direct-\(backend) \(word) \(timing.summary)")
                let result = try SenseSelection.result(from: object, candidates: senses, sentence: sentence)
                #expect(result.chosen == senses[1])
                #expect(!result.sentenceZh.isEmpty)
            }
        }
        await server.shutdown()
    }

    @Test(.enabled(if: Codex.executablePath != nil && ProcessInfo.processInfo.arguments.contains(where: { $0.contains("CodexLatencyBenchmarks") })))
    func productionPathTiming() async throws {
        let server = CodexAppServer()
        let sentence = "We sat on the bank of the river."
        let senses = ["a financial institution", "the land alongside a river"].enumerated().map {
            Sense(id: "\($0.offset)", source: "MW Learner's", headword: "bank", partOfSpeech: "n.",
                  text: $0.element, example: nil, labels: [], isPhrase: false)
        }
        let context = SentenceContext(sentence: sentence, target: (sentence as NSString).range(of: "bank"), complete: true)
        let prompt = SenseSelection.request(context: context, candidates: senses)
        for _ in 0..<2 {
            let timing = LookupTiming("context")
            var text = ""
            for try await snapshot in Codex.snapshots(system: prompt.system, user: { prompt.user }, schema: prompt.schema,
                model: "gpt-6-luna", effort: "low", server: server, timing: timing) { text = snapshot }
            let result = try SenseSelection.result(from: Explainer.jsonObject(text), candidates: senses, sentence: sentence)
            timing.mark("validated")
            timing.finish("applied")
            print("LATENCY production \(timing.summary)")
            #expect(result.chosen == senses[1])
            #expect(!result.sentenceZh.isEmpty)
        }
        await server.shutdown()
    }
}
