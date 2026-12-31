import AppIntents
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Clipboard is read once, then assessed and authorized before any lookup work starts.
struct LookUpIntent: AppIntent {
    static let title: LocalizedStringResource = "Dict 查词"
    static let description = IntentDescription("查英文单词或句子；不填时读取一次剪贴板。剪贴板查询默认仅本机、不记录历史，联网和历史可在 Dict 设置中授权；疑似敏感内容需确认。")
    static let openAppWhenRun = false

    @Parameter(title: "文字", description: "留空就查剪贴板里的文字")
    var text: String?

    static let answerLimit: TimeInterval = 25

    @MainActor
    func perform() async throws -> some IntentResult & ShowsSnippetView {
        let settings = PhoneSetup.refreshSharedSettings()
        let source: PhoneLookupSource = text?.isEmpty == false ? .explicitText : .clipboard
        let decision = PhoneLookupPolicy.resolveInput(text, clipboard: { UIPasteboard.general.string })
        let input = try await authorize(decision, source: source, settings: settings)
        try Task.checkCancellation()
        return .result(view: AnyView(try await Self.card(for: input.text, context: nil, options: input.options, settings: settings)))
    }

    /// Shared by both actions, retaining the exact text that was assessed (never re-reading the clipboard).
    @MainActor
    func authorize(_ decision: PhoneInputDecision, source: PhoneLookupSource,
                   settings: PhoneSettingsSnapshot) async throws -> AuthorizedPhoneInput {
        try Task.checkCancellation()
        let defaults = settings.options(for: source)
        let recordsHistory = settings.trusted && settings.shortcutHistory
        switch decision {
        case .empty: throw PhoneIntentFailure.empty
        case .rejected: throw PhoneIntentFailure.tooLarge
        case let .allowed(text): return AuthorizedPhoneInput(text: text, options: defaults)
        case let .confirmationRequired(text, risk):
            let local = IntentChoiceOption(title: "仅在本机查")
            let online = IntentChoiceOption(title: "继续查询（本次允许联网）")
            let cancel = IntentChoiceOption(title: "取消")
            let picked = try await requestChoice(between: settings.trusted ? [local, online, cancel] : [local, cancel],
                dialog: "剪贴板内容可能包含敏感信息（\(risk.description)，\(text.count) 字符）。联网查询可能将文字或选中的识别句子发送给词典及释义服务。请选择：")
            try Task.checkCancellation()
            if picked == local { return AuthorizedPhoneInput(text: text, options: .localOnly) }
            guard settings.trusted, picked == online else { throw CancellationError() }
            return AuthorizedPhoneInput(text: text,
                options: PhoneLookupOptions(allowsNetwork: true,
                    recordsHistory: recordsHistory, allowsLocalModel: true))
        }
    }

    /// Model callbacks cannot persist. Commit a single final snapshot only after a successful wait or timeout.
    @MainActor
    static func card(for query: String, context: SentenceContext?, options requestedOptions: PhoneLookupOptions,
                     settings: PhoneSettingsSnapshot) async throws -> SnippetCard {
        try Task.checkCancellation()
        let options = settings.trusted ? requestedOptions : .localOnly
        let model = LookupModel()
        model.services = PhoneLookupServices.make(options: options, engines: settings.engines, settings: settings)
        defer { model.cancel() }
        try Task.checkCancellation()
        model.lookup(query, context: context)
        let end = Date().addingTimeInterval(answerLimit)
        while Date() < end, model.mwState == .loading || model.translating || model.contextState == .loading {
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        try Task.checkCancellation()
        var snapshot = SnippetCard.Snapshot(model, options: options, warning: settings.warning)
        if options.recordsHistory, let record = model.historyRecord(includingPartialExplanation: true) {
            try Task.checkCancellation()
            let history = HistoryStore.shared
            try Task.checkCancellation()
            if let id = history.begin(query: record.query, sentence: record.sentence) {
                history.update(id, with: record.snapshot)
            } else {
                snapshot.historyNote = "本次查词未保存：\(history.failure ?? "历史写入失败")"
            }
            if let failure = history.failure { snapshot.historyNote = "历史保存提示：\(failure)" }
        }
        return SnippetCard(snapshot: snapshot)
    }
}

struct AuthorizedPhoneInput {
    let text: String
    let options: PhoneLookupOptions
}

enum PhoneIntentFailure: LocalizedError {
    case empty, tooLarge
    var errorDescription: String? {
        switch self {
        case .empty: return "没有文字：请提供文字，或先拷贝要查询的词。"
        case .tooLarge: return "文字超过查询上限（4000 字符或 64 KiB），未进行查询。"
        }
    }
}

/// Only the image is unconditionally on-device. Text follows this request's separately authorized policy.
struct LookUpOnScreenIntent: AppIntent {
    static let title: LocalizedStringResource = "Dict 查词（截屏）"
    static let description = IntentDescription("在设备上识别截屏，不保存或上传图像。默认仅本机查剪贴板中的词，不记录历史；开启联网后，文字、所选句子及候选词可能发送给词典及释义服务。放在「拍摄截屏」后运行。")
    static let openAppWhenRun = false

    @Parameter(title: "截屏", description: "「拍摄截屏」得到的图像", supportedContentTypes: [.image])
    var screen: IntentFile

    @MainActor
    func perform() async throws -> some IntentResult & ShowsSnippetView {
        let settings = PhoneSetup.refreshSharedSettings()
        let decision = PhoneLookupPolicy.resolveInput(nil, source: .screenshotClipboard, clipboard: { UIPasteboard.general.string })
        let input = try await LookUpIntent().authorize(decision, source: .screenshotClipboard, settings: settings)
        try Task.checkCancellation()
        var context: SentenceContext?
        if Prompts.classify(input.text) != .sentence {
            do {
                let found = try await PhoneScreenOCR.contexts(for: input.text, imageData: screen.data)
                try Task.checkCancellation()
                context = try await choose(among: found)
            } catch PhoneScreenOCR.Failure.recognitionFailed {
                try Task.checkCancellation()
                let alone = IntentChoiceOption(title: "只查这个词")
                let cancel = IntentChoiceOption(title: "取消")
                let picked = try await requestChoice(between: [alone, cancel], dialog: "无法识别截屏。是否按已授权的方式只查这个词？")
                try Task.checkCancellation()
                guard picked == alone else { throw CancellationError() }
            }
        }
        try Task.checkCancellation()
        return .result(view: AnyView(try await LookUpIntent.card(for: input.text, context: context, options: input.options, settings: settings)))
    }

    @MainActor
    private func choose(among contexts: [SentenceContext]) async throws -> SentenceContext? {
        try Task.checkCancellation()
        guard contexts.count > 1 else { return contexts.first }
        let shown = Array(contexts.prefix(PhoneLookupPolicy.candidateLimit))
        let options = shown.map { IntentChoiceOption(title: "\(PhoneLookupPolicy.excerpt($0))") }
        let alone = IntentChoiceOption(title: "只查这个词")
        let picked = try await requestChoice(between: options + [alone], dialog: "\(PhoneLookupPolicy.candidateDialog(total: contexts.count))")
        try Task.checkCancellation()
        return options.firstIndex(of: picked).map { shown[$0] }
    }
}

/// A Shortcuts snippet is immutable once returned; no work continues to fill history later.
struct SnippetCard: View {
    struct Snapshot {
        let word: String
        let prons: [Pronunciation]
        let explanation: String
        let note: String?
        let warning: String?
        let engine: String
        let localGlosses: [String]
        var historyNote: String?
        let sentence: String?
        let meaning: String?
        let sentenceZh: String?
        let sense: String?

        @MainActor
        init(_ model: LookupModel, options: PhoneLookupOptions, warning: String?) {
            self.warning = [warning, PhoneSetup.keyReadWarning()].compactMap { $0 }.joined(separator: "\n")
            word = model.headword.isEmpty ? model.query : model.headword
            prons = model.prons
            localGlosses = model.showsLocalReference ? model.localGlosses : []
            if !options.allowsNetwork {
                note = model.localGlosses.isEmpty
                    ? "本机词典未收录；本次仅使用可用的 Apple 本机模型，不联网、不记录历史。"
                    : "本次仅在本机查询，不联网、不记录历史。"
            } else {
                note = model.missingMWKey ? "还没有填写 Merriam-Webster key（在 Dict 的设置里）" : model.engineNote
            }
            sentence = model.sentenceContext?.sentence
            var meaning: String?, sentenceZh: String?, sense: String?
            switch model.contextState {
            case let .result(result):
                meaning = result.meaningZh.isEmpty ? nil : result.meaningZh
                sentenceZh = result.sentenceZh.isEmpty ? nil : result.sentenceZh
                sense = result.chosen.map { $0.text + "（\(MWAPI.fullTitle($0.source))）" }
            case let .failed(message): meaning = message
            case .loading: meaning = "本句中的意思未能在 \(Int(LookUpIntent.answerLimit)) 秒内生成；本次已停止，需重新查询。"
            case .none: break
            }
            self.meaning = meaning
            self.sentenceZh = sentenceZh
            self.sense = sense
            if model.sentenceContext != nil {
                explanation = ""
                engine = model.contextEngine
            } else {
                if model.translating {
                    explanation = model.translation.isEmpty ? "释义未能在 \(Int(LookUpIntent.answerLimit)) 秒内生成，请重新查询。"
                        : model.translation + "\n\n（释义未生成完，本次已停止，请重新查询）"
                } else if let error = model.translationError {
                    explanation = error
                } else {
                    explanation = model.translation
                }
                engine = model.engine
            }
        }
    }

    let snapshot: Snapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(snapshot.word).font(.system(size: 26, weight: .semibold, design: .serif))
            ForEach(snapshot.prons.prefix(2)) { p in
                HStack(spacing: 8) {
                    if !p.partOfSpeech.isEmpty { Text(p.partOfSpeech).font(.caption.italic()).foregroundStyle(.secondary) }
                    if !p.transcription.isEmpty { Text("\\\(p.transcription)\\") }
                    if let ipa = p.ipa, !ipa.isEmpty { Text("/\(ipa)/").foregroundStyle(.secondary) }
                }
            }
            if let warning = snapshot.warning, !warning.isEmpty {
                Text(warning).font(.caption).foregroundStyle(.orange)
            }
            if let note = snapshot.note { Text(note).font(.caption).foregroundStyle(.orange) }
            if let sentence = snapshot.sentence {
                VStack(alignment: .leading, spacing: 4) {
                    Text("本句中的意思").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(sentence).font(.footnote).foregroundStyle(.secondary).lineLimit(4)
                    if let meaning = snapshot.meaning { Text(meaning).font(.headline) }
                    if let sense = snapshot.sense { Text(sense).font(.caption).foregroundStyle(.secondary).lineLimit(3) }
                    if let zh = snapshot.sentenceZh { Text("译：\(zh)").font(.callout) }
                }
            }
            if !snapshot.localGlosses.isEmpty {
                Text(snapshot.sentence == nil ? "本地词典" : "本地词典 · 常用释义").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(Array(snapshot.localGlosses.prefix(3).enumerated()), id: \.offset) { _, gloss in Text(gloss).font(.callout) }
            }
            if !snapshot.explanation.isEmpty { Text(CardView.markdown(snapshot.explanation)).font(.callout) }
            if !snapshot.engine.isEmpty { Text(snapshot.engine).font(.caption2).foregroundStyle(.tertiary) }
            if let note = snapshot.historyNote { Text(note).font(.caption).foregroundStyle(.orange) }
        }
        .padding()
    }
}

struct DictShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: LookUpIntent(), phrases: ["用 \(.applicationName) 查剪贴板", "用 \(.applicationName) 查词"],
                    shortTitle: "Dict 查词", systemImageName: "character.book.closed")
    }
}
