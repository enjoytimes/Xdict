import Foundation
import Testing
@testable import Dict

@MainActor struct WordContrastTests {
    private func sampleObject(antonymWord: String = "manifest",
                              leftTemplate: String = "iceberg",
                              rightTemplate: String = "trajectory") -> [String: Any] {
        [
            "synonym_word": "potential",
            "synonym_relation": "confusable",
            "synonym_word_bullet": "已经存在，但尚未显现或激活，强调隐蔽性。",
            "synonym_other_bullet": "目前尚未实现，但未来有可能实现，强调可能性。",
            "synonym_left_template": leftTemplate,
            "synonym_left_tone": "blue",
            "synonym_left_label_1": "表面",
            "synonym_left_label_2": "已经存在",
            "synonym_left_footer": "隐藏 → 显现",
            "synonym_right_template": rightTemplate,
            "synonym_right_tone": "green",
            "synonym_right_label_1": "现在",
            "synonym_right_label_2": "未来可能",
            "synonym_right_footer": "可能 → 实现",
            "synonym_takeaway": "latent 的核心是 hidden，potential 的核心是 possible。",
            "antonym_word": antonymWord,
            "antonym_word_bullet": "潜伏在表面之下，尚未显露。",
            "antonym_other_bullet": "显而易见，已经完全表露在外。",
            "antonym_left_template": "iceberg",
            "antonym_left_tone": "blue",
            "antonym_left_label_1": "表面",
            "antonym_left_label_2": "隐藏",
            "antonym_left_footer": "未显现",
            "antonym_right_template": "contrast",
            "antonym_right_tone": "orange",
            "antonym_right_label_1": "外显",
            "antonym_right_label_2": "清晰可见",
            "antonym_right_footer": "已显现",
            "antonym_takeaway": "latent 藏于暗处，manifest 显于明处。",
        ]
    }

    @Test func schemaUsesOnlyFlatDialectSupportedByAllBackends() throws {
        let data = try JSONSerialization.data(withJSONObject: WordContrast.schema)
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(!text.contains("anyOf"))
        #expect(!text.contains("oneOf"))
        #expect(!text.contains("$ref"))
        #expect(!text.contains("\"null\""))
        let props = try #require(WordContrast.schema["properties"] as? [String: Any])
        let required = try #require(WordContrast.schema["required"] as? [String])
        #expect(Set(props.keys) == Set(required))
        #expect(WordContrast.schema["additionalProperties"] as? Bool == false)
    }

    @Test func parserValidatesPairsAndKeepsTextWhenDiagramIsInvalid() throws {
        let full = WordContrast.parse(from: sampleObject(), word: "latent")
        #expect(full.synonym?.relation == .confusable)
        #expect(full.synonym?.other == "potential")
        #expect(full.synonym?.cards?.left.template == .iceberg)
        #expect(full.synonym?.cards?.right.template == .trajectory)
        #expect(full.antonym?.other == "manifest")

        // Empty antonym is valid (e.g. concrete nouns).
        let noAntonym = WordContrast.parse(from: sampleObject(antonymWord: ""), word: "latent")
        #expect(noAntonym.synonym != nil)
        #expect(noAntonym.antonym == nil)

        // Self-comparison, mixed Chinese/English, and URLs are rejected.
        let selfAntonym = WordContrast.parse(from: sampleObject(antonymWord: "Latent"), word: "latent")
        #expect(selfAntonym.antonym == nil)
        let chineseAntonym = WordContrast.parse(from: sampleObject(antonymWord: "明显"), word: "latent")
        #expect(chineseAntonym.antonym == nil)
        let mixedAntonym = WordContrast.parse(from: sampleObject(antonymWord: "明显 (manifest)"), word: "latent")
        #expect(mixedAntonym.antonym == nil)
        let urlAntonym = WordContrast.parse(from: sampleObject(antonymWord: "https://example.com"), word: "latent")
        #expect(urlAntonym.antonym == nil)

        // Legitimate empty (no natural synonym or antonym) parses as an empty contrast without throwing.
        var emptyObj = sampleObject(antonymWord: "")
        emptyObj["synonym_word"] = ""
        emptyObj["synonym_relation"] = "none"
        let empty = WordContrast.parse(from: emptyObj, word: "Paris")
        #expect(empty.isEmpty)

        // Opposite templates parse cleanly.
        let opp = WordContrast.parse(from: sampleObject(leftTemplate: "scaleLow", rightTemplate: "scaleHigh"), word: "scarce")
        #expect(opp.synonym?.cards?.left.template == .scaleLow)
        #expect(opp.synonym?.cards?.right.template == .scaleHigh)

        // Invalid / `.none` template drops the diagram while keeping reliable text.
        let textOnly = WordContrast.parse(from: sampleObject(leftTemplate: "none"), word: "latent")
        #expect(textOnly.synonym != nil)
        #expect(textOnly.synonym?.cards == nil)
        #expect(textOnly.synonym?.takeaway.contains("hidden") == true)
    }

    @Test func cloudOnlyRoutingBlocksOfflineAndClearsOfflineLocal() async throws {
        var offlineTransports = ModelTransports.fake(structured: { _, _ in [:] })
        offlineTransports.isOffline = { true }
        offlineTransports.offlineLocal = { _, _, _, _ in AsyncThrowingStream { $0.finish() } }

        await #expect(throws: WordContrast.AvailabilityError.offlineCloudOnly) {
            _ = try await WordContrast.route(engines: [.codex, .claudeCode], transports: offlineTransports, allowLocal: false)
        }

        var onlineTransports = offlineTransports
        onlineTransports.isOffline = { false }
        let (engines, routed) = try await WordContrast.route(engines: [.codex, .local, .claudeCode], transports: onlineTransports, allowLocal: false)
        #expect(engines == [.codex, .claudeCode])
        #expect(routed.offlineLocal == nil)

        await #expect(throws: WordContrast.AvailabilityError.cloudEngineRequired) {
            _ = try await WordContrast.route(engines: [.local], transports: onlineTransports, allowLocal: false)
        }
    }

    @Test func lookupModelWaitsForSenseCachesAndRefetchesOnOverride() async throws {
        let senseGate = Gate()
        var contrastCalls = 0
        let transports = ModelTransports.fake(structured: { schema, user in
            let props = schema["properties"] as? [String: Any]
            if props?["synonym_word"] != nil {
                contrastCalls += 1
                return self.sampleObject(antonymWord: user.contains("sense-2") ? "overt" : "manifest")
            }
            if props?["chosen"] == nil { return ["meaning_zh": "潜在的"] }
            await senseGate.wait()
            return ["status": "matched", "chosen": 1, "meaning_zh": "潜在的", "sentence_zh": "存在潜在风险。"]
        })
        let senses = [
            Sense(id: "sense-1", source: "MW", headword: "latent", partOfSpeech: "adjective", text: "present but not visible", example: nil, labels: [], isPhrase: false),
            Sense(id: "sense-2", source: "MW", headword: "latent", partOfSpeech: "adjective", text: "sense-2 alternate meaning", example: nil, labels: [], isPhrase: false),
        ]
        let entry = MWEntry(headword: "latent", prons: [], definitions: [DefinitionGroup(partOfSpeech: "adjective", definitions: ["present but not visible"])])
        let context = try #require(SentenceContext.locating("latent", in: "There is a latent risk in the plan."))

        let model = LookupModel()
        model.services = LookupServices(
            dictionary: { _ in .found(entry) },
            transports: transports,
            gather: { _, _ in (senses, nil, [], nil, ["latent"]) },
            engines: { [.codex] },
            autoPlay: { false },
            wordContrastEnabled: { true },
            allowLocalContrast: { false }
        )
        defer { model.cancel() }

        model.lookup("latent", context: context)
        #expect(await eventually { model.mwState == .found && model.contextState == .loading })
        // Expanding while sense is loading enters `.waiting` and does NOT fire contrast yet.
        model.showWordContrast = true
        #expect(model.contrastState == .waiting)
        #expect(contrastCalls == 0)

        // Once sense finishes, contrast fires automatically once.
        await senseGate.open()
        #expect(await eventually { if case .result = model.contrastState { return true }; return false })
        #expect(contrastCalls == 1)

        // Collapsing and re-expanding hits cache without another model call.
        model.showWordContrast = false
        model.showWordContrast = true
        #expect(contrastCalls == 1)

        // Overriding the chosen sense invalidates and refetches for the new sense.
        model.choose(senses[1])
        #expect(await eventually {
            if case let .result(c) = model.contrastState { return c.antonym?.other == "overt" }
            return false
        })
        #expect(contrastCalls == 2)
    }

    @Test func disabledSettingAndSentencesNeverTriggerContrast() async throws {
        var calls = 0
        let transports = ModelTransports.fake(structured: { _, _ in
            calls += 1
            return self.sampleObject()
        })
        let model = LookupModel()
        model.services = LookupServices(
            dictionary: { _ in .notFound(suggestions: []) },
            transports: transports,
            gather: { _, _ in ([], nil, [], nil, []) },
            engines: { [.codex] },
            autoPlay: { false },
            wordContrastEnabled: { false }
        )
        defer { model.cancel() }
        model.lookup("latent")
        #expect(await eventually { model.mwState == .notFound([]) })
        model.showWordContrast = true
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(calls == 0)
        #expect(model.contrastState == .idle)

        // Even with setting enabled, full sentences never trigger contrast.
        model.services.wordContrastEnabled = { true }
        model.lookup("The quick brown fox jumps over the lazy dog.")
        model.showWordContrast = true
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(calls == 0)
        #expect(model.contrastState == .idle)
    }

    @Test func collapseDuringLoadingResetsAndUnavailableCanRecover() async throws {
        let firstGate = Gate()
        var calls = 0
        var offline = false
        var transports = ModelTransports.fake(structured: { _, _ in
            calls += 1
            if calls == 1 {
                await firstGate.wait()
                return self.sampleObject(antonymWord: "stale")
            }
            return self.sampleObject(antonymWord: "fresh")
        })
        transports.isOffline = { offline }
        transports.offlineLocal = { _, _, _, _ in AsyncThrowingStream { $0.finish() } }

        let model = LookupModel()
        model.services = LookupServices(
            dictionary: { _ in .notFound(suggestions: []) },
            transports: transports,
            gather: { _, _ in ([], nil, [], nil, []) },
            engines: { [.codex] },
            autoPlay: { false },
            wordContrastEnabled: { true },
            allowLocalContrast: { false }
        )
        defer { model.cancel() }

        // 1. Expand while loading, collapse mid-flight -> resets to `.idle`, re-expand starts fresh request, stale reply is ignored.
        model.lookup("latent")
        #expect(await eventually { model.mwState == .notFound([]) })
        model.showWordContrast = true
        #expect(await eventually { model.contrastState == .loading && calls == 1 })
        model.showWordContrast = false
        #expect(model.contrastState == .idle)

        model.showWordContrast = true
        #expect(await eventually {
            if case let .result(c) = model.contrastState { return c.antonym?.other == "fresh" }
            return false
        })
        await firstGate.open()
        try await Task.sleep(nanoseconds: 30_000_000)
        if case let .result(c) = model.contrastState {
            #expect(c.antonym?.other == "fresh")
        } else {
            Issue.record("Expected fresh contrast result")
        }

        // 2. Offline -> `.unavailable`, then back online -> re-expand recovers cleanly.
        offline = true
        model.lookup("scarce")
        #expect(await eventually { model.mwState == .notFound([]) })
        model.showWordContrast = true
        #expect(await eventually { if case .unavailable = model.contrastState { return true }; return false })
        offline = false
        model.showWordContrast = false
        model.showWordContrast = true
        #expect(await eventually { if case .result = model.contrastState { return true }; return false })
    }

    @Test func nounsLoadContrastIncludingContextualNounSenses() async throws {
        var calls = 0
        let transports = ModelTransports.fake(structured: { schema, _ in
            let props = schema["properties"] as? [String: Any]
            if props?["synonym_word"] != nil {
                calls += 1
                return self.sampleObject()
            }
            if props?["chosen"] == nil { return ["meaning_zh": "记录"] }
            return ["status": "matched", "chosen": 1, "meaning_zh": "记录", "sentence_zh": "保留记录。"]
        })

        // Abstract nouns must reach the model, just like other parts of speech.
        let appleEntry = MWEntry(headword: "freedom", prons: [], definitions: [
            DefinitionGroup(partOfSpeech: "noun", definitions: ["the state of being free"])
        ])
        let model = LookupModel()
        model.services = LookupServices(
            dictionary: { _ in .found(appleEntry) },
            transports: transports,
            gather: { _, _ in ([], nil, [], nil, []) },
            engines: { [.codex] },
            autoPlay: { false },
            wordContrastEnabled: { true },
            allowLocalContrast: { false }
        )
        defer { model.cancel() }
        model.lookup("freedom")
        #expect(await eventually { model.mwState == .found })
        model.showWordContrast = true
        #expect(await eventually { if case .result = model.contrastState { return true }; return false })
        #expect(calls == 1)

        // A noun selected in context is eligible too.
        let recordSenses = [
            Sense(id: "r1", source: "MW", headword: "record", partOfSpeech: "noun", text: "an official written account", example: nil, labels: [], isPhrase: false),
            Sense(id: "r2", source: "MW", headword: "record", partOfSpeech: "verb", text: "to set down in writing", example: nil, labels: [], isPhrase: false),
        ]
        let recordEntry = MWEntry(headword: "record", prons: [], definitions: [
            DefinitionGroup(partOfSpeech: "noun", definitions: ["an official written account"]),
            DefinitionGroup(partOfSpeech: "verb", definitions: ["to set down in writing"]),
        ])
        model.services.dictionary = { _ in .found(recordEntry) }
        model.services.gather = { _, _ in (recordSenses, "noun", [], nil, ["record"]) }
        let context = try #require(SentenceContext.locating("record", in: "Keep a record of every payment."))
        model.lookup("record", context: context)
        #expect(await eventually { if case .result = model.contextState { return true }; return false })
        model.showWordContrast = true
        #expect(await eventually { if case .result = model.contrastState { return true }; return false })
        #expect(calls == 2)

        // Switching sense refetches the contrast.
        model.choose(recordSenses[1])
        #expect(await eventually { if case .result = model.contrastState { return true }; return false })
        #expect(calls == 3)
    }

    @Test func emptyComparisonHasExplicitUnavailableStateAndIsCached() async {
        var calls = 0
        let model = LookupModel()
        model.services = LookupServices(
            dictionary: { _ in .notFound(suggestions: []) },
            transports: .fake(structured: { _, _ in calls += 1; return [:] }),
            gather: { _, _ in ([], nil, [], nil, []) },
            engines: { [.codex] }, autoPlay: { false },
            wordContrastEnabled: { true }, allowLocalContrast: { false }
        )
        defer { model.cancel() }
        model.lookup("Paris")
        #expect(await eventually { model.mwState != .loading })
        model.showWordContrast = true
        #expect(await eventually { if case .unavailable = model.contrastState { return true }; return false })
        let completed = calls
        model.showWordContrast = false
        model.showWordContrast = true
        #expect(calls == completed)
        if case let .unavailable(message) = model.contrastState { #expect(!message.isEmpty) }
        else { Issue.record("Empty result must never render a blank result or idle state") }
        #expect(WordContrast.isEligible("freedom"))
        #expect(WordContrast.isEligible("empathy"))
        #expect(WordContrast.isEligible("failure"))
        #expect(!WordContrast.isEligible(""))
    }

    @Test func identicalTemplatesDropDiagramAndBulletsStripLeadingTerm() {
        // Reproduces the reported `toward` vs `near` bug: both `boundaryIn` + identical footer + repeated word prefix.
        var dup = sampleObject(antonymWord: "", leftTemplate: "boundaryIn", rightTemplate: "boundaryIn")
        dup["synonym_word"] = "near"
        dup["synonym_word_bullet"] = "toward 表示朝某处靠近。"
        dup["synonym_other_bullet"] = "near：表示处在某地附近。"
        dup["synonym_left_footer"] = "接近 → 邻近"
        dup["synonym_right_footer"] = "接近 → 邻近"
        let parsed = WordContrast.parse(from: dup, word: "toward")
        #expect(parsed.synonym != nil)
        #expect(parsed.synonym?.cards == nil)
        #expect(parsed.synonym?.wordBullet == "表示朝某处靠近。")
        #expect(parsed.synonym?.otherBullet == "表示处在某地附近。")

        // Every drawable template paired with itself drops the diagram cleanly.
        for template in WordContrast.Template.drawableCases {
            let same = WordContrast.parse(from: sampleObject(leftTemplate: template.rawValue, rightTemplate: template.rawValue), word: "latent")
            #expect(same.synonym != nil)
            #expect(same.synonym?.cards == nil)
        }

        // Distinct templates (including `trajectory` vs `adjacent`) keep the diagram; identical footers are cleared.
        var distinctSameFooter = sampleObject(antonymWord: "", leftTemplate: "trajectory", rightTemplate: "adjacent")
        distinctSameFooter["synonym_left_footer"] = "接近 → 邻近"
        distinctSameFooter["synonym_right_footer"] = "接近 → 邻近"
        let kept = WordContrast.parse(from: distinctSameFooter, word: "toward")
        #expect(kept.synonym?.cards?.left.template == .trajectory)
        #expect(kept.synonym?.cards?.right.template == .adjacent)
        #expect(kept.synonym?.cards?.left.footer == "")
        #expect(kept.synonym?.cards?.right.footer == "")

        // Safe word-boundary stripping: never corrupts longer words or strips to empty.
        #expect(WordContrast.stripLeadingTerm("nearby 很近", term: "near") == "nearby 很近")
        #expect(WordContrast.stripLeadingTerm("toward 朝向", term: "to") == "toward 朝向")
        #expect(WordContrast.stripLeadingTerm("toward", term: "toward") == "toward")
        #expect(WordContrast.stripLeadingTerm("Toward: 朝向某处", term: "toward") == "朝向某处")
    }
}
