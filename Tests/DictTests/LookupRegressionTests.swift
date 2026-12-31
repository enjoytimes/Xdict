import Foundation
import CoreGraphics
import Testing
@testable import Dict

struct LookupRegressionTests {
    private func fixture(columns: [[String]], spacesBetweenColumns: Bool = true) -> (String, [(NSRange, CGRect)]) {
        var text = ""
        var boxes: [(NSRange, CGRect)] = []
        for (column, rows) in columns.enumerated() {
            for (row, line) in rows.enumerated() {
                if !text.isEmpty, row > 0 || spacesBetweenColumns { text += " " }
                let offset = text.utf16.count
                text += line
                let words = try! NSRegularExpression(pattern: #"\S+"#).matches(in: line, range: NSRange(location: 0, length: line.utf16.count))
                for word in words {
                    boxes.append((NSRange(location: offset + word.range.location, length: word.range.length),
                                  CGRect(x: 40 + column * 500 + word.range.location * 7, y: 200 + row * 22,
                                         width: word.range.length * 7, height: 16)))
                }
            }
        }
        return (text, boxes)
    }

    @Test func aGrammaticalSentenceStopsAtItsCaptionColumn() throws {
        let columns = [
            ["The debts are defaulted on and/or enough", "money is created to alleviate the squeeze,"],
            ["The debt service requirements are", "reduced in some other way (e.g.", "forbearance) and/or"],
            ["The currency depreciates much more", "than inflation picks up, so that the", "country's assets become competitive."]
        ]
        let (text, boxes) = fixture(columns: columns)
        let selection = (text as NSString).range(of: "forbearance")
        let window = try #require(ScreenText.columnWindow(in: text, selection: selection, box: { range in boxes.first { $0.0 == range }?.1 }))
        #expect(window.text == columns[1].joined(separator: "\n"))
        #expect((window.text as NSString).substring(with: window.selection) == "forbearance")
        var log: [String] = []
        let context = try #require(ContextCapture.sentence(in: window.text, around: window.selection, selected: "forbearance", log: &log))
        #expect(context.sentence == columns[1].joined(separator: " "))
        #expect(!context.sentence.contains("currency") && !context.sentence.contains("squeeze"))
    }

    @Test func aNormalWrappedParagraphKeepsItsSentence() {
        let (text, boxes) = fixture(columns: [["The debt service requirements are", "reduced in some other way (e.g.", "forbearance) and/or the currency falls."]])
        let selection = (text as NSString).range(of: "forbearance")
        #expect(ScreenText.columnWindow(in: text, selection: selection, box: { range in boxes.first { $0.0 == range }?.1 }) == nil)
        #expect(ScreenText.columnWindow(in: text, selection: selection, box: { _ in nil }) == nil)
        #expect(ScreenText.columnWindow(in: text, selection: selection, box: { _ in .zero }) == nil)
        #expect(ScreenText.columnWindow(in: text, selection: selection, box: { range in boxes.first { $0.0 == range }?.1 }, timeLeft: { false }) == nil)
    }

    @Test func chromeCanGlueColumnTextWithoutSpaces() throws {
        let columns = [["They create money to alleviate the", "squeeze,"],
                       ["The debt service requirements are", "reduced (e.g. forbearance) and/or"],
                       ["The currency depreciates much more", "than inflation picks up."]]
        let (text, boxes) = fixture(columns: columns, spacesBetweenColumns: false)
        #expect(text.contains("squeeze,The") && text.contains("and/orThe"))
        let selection = (text as NSString).range(of: "forbearance")
        let window = try #require(ScreenText.columnWindow(in: text, selection: selection, box: { range in boxes.first { $0.0 == range }?.1 }))
        #expect(window.text == columns[1].joined(separator: "\n"))
        #expect((window.text as NSString).substring(with: window.selection) == "forbearance")
    }

    @Test func codexChoiceSurvivesModelCacheChanges() throws {
        let suite = "dict-model-regression-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("gpt-6.1-sol", forKey: Codex.modelKey)
        let refreshed = [(id: "gpt-6-luna", name: "GPT-6-Luna")]
        #expect(Codex.model(in: defaults, among: refreshed) == "gpt-6.1-sol")
        #expect(Codex.model(in: defaults, among: []) == "gpt-6.1-sol")
        #expect(Codex.name(for: "gpt-6.1-sol", among: refreshed) == "GPT-6.1-Sol")
        #expect(Codex.model(selected: "", among: []) == Codex.preferredModel)
        let command = Codex.command(system: "s", schema: nil, model: Codex.model(in: defaults, among: refreshed), effort: "low")
        let m = try #require(command.arguments.firstIndex(of: "-m"))
        try #require(m + 1 < command.arguments.count)
        #expect(command.arguments[m + 1] == "gpt-6.1-sol")
        #expect(command.arguments.contains("model_reasoning_effort=low"))
    }

    @Test func mediumOnlyModelsRemainUsable() {
        let cache = Data(#"{"models":[{"slug":"medium-only","supported_reasoning_levels":[{"effort":"medium"}]}]}"#.utf8)
        #expect(Codex.supportedEffort("low", for: "medium-only", cache: cache) == "medium")
        #expect(Codex.supportedEffort("low", for: "other", cache: cache) == "low")
        let highOnly = Data(#"{"models":[{"slug":"high-only","supported_reasoning_levels":[{"effort":"high"}]}]}"#.utf8)
        #expect(Codex.supportedEffort("low", for: "high-only", cache: highOnly) == "high")
    }

    @Test func camelCaseInsideACaptionStaysInTheSameColumn() throws {
        let rows = ["The iPhone and YouTube use JavaScript.", "GitHub and McDonald appear beside it."]
        let (text, boxes) = fixture(columns: [rows, ["Another column starts here.", "Its text must stay separate."]])
        for word in ["iPhone", "YouTube", "JavaScript", "GitHub", "McDonald"] {
            let selection = (text as NSString).range(of: word)
            let window = try #require(ScreenText.columnWindow(in: text, selection: selection, box: { range in
                guard let (whole, frame) = boxes.first(where: { NSIntersectionRange($0.0, range) == range }) else { return nil }
                return CGRect(x: frame.minX + CGFloat(range.location - whole.location) * 7, y: frame.minY,
                              width: CGFloat(range.length) * 7, height: frame.height)
            }))
            #expect(window.text == rows.joined(separator: "\n"))
            #expect((window.text as NSString).substring(with: window.selection) == word)
        }
    }

    @MainActor @Test func changingSettingsDuringARequestKeepsItsDisplayedModel() async throws {
        var setting = "model-a"
        var called: [String] = []
        var shown: [String] = []
        func configured(_ model: String) -> ModelTransports {
            ModelTransports(isAvailable: { _ in true }, displayName: { _ in model },
                stream: { _, _, _ in
                    called.append(model)
                    return AsyncThrowingStream { $0.yield("answer"); $0.finish() }
                }, structured: { _, _, user, _ in
                    _ = try await user()
                    called.append(model)
                    return ["answer": "ok"]
                }, local: { _, _, _, _ in AsyncThrowingStream { $0.finish() } })
        }
        var transports = configured("unused")
        transports.snapshot = { configured(setting) }
        try await Explainer.run(system: "s", user: "u", localModel: "local", engines: [.codex], transports: transports,
            onEngine: { shown.append($0); setting = "model-b" }, onNote: { _ in }, onChunk: { _ in })
        _ = try await Explainer.structured(system: "s", user: "u", schema: [:], localModel: "local", engines: [.codex],
            transports: transports, onEngine: { shown.append($0); setting = "model-c" }, onNote: { _ in })
        #expect(shown == ["model-a", "model-b"])
        #expect(called == shown)
    }

    @Test func remindersResumeAtLocalMidnightAndNeverPersists() throws {
        let suite = "dict-reminder-regression-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 14, hour: 23, minute: 59))!
        #expect(FallbackReminders.isVisible(in: defaults, now: now))
        FallbackReminders.silenceToday(in: defaults, now: now, calendar: calendar)
        #expect(!FallbackReminders.isVisible(in: defaults, now: now.addingTimeInterval(59)))
        #expect(FallbackReminders.isVisible(in: defaults, now: now.addingTimeInterval(60)))
        defaults.set(true, forKey: FallbackReminders.neverKey)
        #expect(!FallbackReminders.isVisible(in: defaults, now: now.addingTimeInterval(86400)))
        defaults.set(false, forKey: FallbackReminders.neverKey)
        #expect(FallbackReminders.isVisible(in: defaults, now: now.addingTimeInterval(86400)))
    }

    @Test func existingReminderPreferencesSurviveTheSharedSetting() throws {
        let suite = "dict-shared-reminder-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // A choice saved by 1.11.1 now controls every model's notice.
        defaults.set(true, forKey: "claudeCodeNeverRemind")
        #expect(!FallbackReminders.isVisible(in: defaults))
        defaults.set(false, forKey: "claudeCodeNeverRemind")
        defaults.set(Date().addingTimeInterval(3600).timeIntervalSince1970, forKey: "claudeCodeRemindAfter")
        #expect(!FallbackReminders.isVisible(in: defaults))
        #expect(FallbackReminders.isVisible(in: defaults, now: Date().addingTimeInterval(3601)))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["DICT_CODEX_BENCH"] == "1"))
    func codexLatencyComparison() async throws {
        let examples = [
            ("The debt service requirements are reduced in some other way (e.g. forbearance) and/or", "forbearance", "1. patient self-control 2. refraining from enforcing a debt that is due", 2),
            ("We sat on the bank of the river.", "bank", "1. a financial institution 2. the land alongside a river", 2),
            ("I took his advice into account before deciding.", "account", "1. a report or description 2. consideration of something", 2)
        ]
        for effort in ["medium", "low"] {
            for (sentence, word, candidates, expected) in examples {
                let started = Date()
                let object = try await Codex.structured(system: SenseSelection.system,
                    user: { "Sentence: \(sentence)\nWord: \(word)\nSenses: \(candidates)" }, schema: SenseSelection.schema,
                    model: "gpt-6-luna", effort: effort)
                print("CODEX_BENCH \(effort) \(word) \(String(format: "%.2f", Date().timeIntervalSince(started))) s: \(object)")
                #expect(object["chosen"] as? Int == expected)
                #expect(SenseSelection.containsChinese(object["meaning_zh"] as? String ?? ""))
                #expect(SenseSelection.containsChinese(object["sentence_zh"] as? String ?? ""))
            }
        }
    }
}
