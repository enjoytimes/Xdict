import SwiftUI
import UIKit

/// The lookup card on iPhone: the word, its pronunciations, the explanation as it streams, and the dictionaries'
/// definitions. The same card the Mac's popup shows, laid out for a phone, in the app and in the share-sheet action.
struct CardView: View {
    @ObservedObject var model: LookupModel
    /// Opens the app's settings (nil in the extension, which can only say where they are).
    var openSettings: (() -> Void)?
    /// Explicit in the extension. Nil permits only the app's already-injected store, never an implicit singleton.
    var historyRecorder: PhoneHistoryRecorder? = nil
    @State private var showCandidates = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let hint = PhoneSetup.keyReadWarning() {
                Text(hint).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else if model.missingMWKey { keyHint }
            if model.sentenceContext != nil { contextCard }
            if model.mwState != .idle && model.mwState != .skipped { header }
            if model.sentenceContext != nil {
                // In a sentence, what the word means there comes first; its common senses wait until asked for.
                if model.mwState != .loading {
                    DisclosureGroup("常用释义 · 全部常见意思", isExpanded: $model.showFullEntry) { explanation.padding(.top, 4) }
                }
            } else if model.translating || !model.translation.isEmpty || model.translationError != nil {
                explanation
            }
            if model.showsLocalReference { localReference }
            if !model.definitionSources.isEmpty { definitions }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - The word in its sentence

    /// Which sense the word carries in the sentence it was tapped in, as the Mac's popup shows it.
    @ViewBuilder private var contextCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("本句中的意思").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                if let context = model.sentenceContext {
                    SpeakButton(text: context.sentence, onStart: { model.userStartedAudio() })
                }
                Spacer()
                Text(model.contextEngine).font(.caption2).foregroundStyle(.tertiary)
            }
            if let note = model.contextNote {
                Text(note).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            switch model.contextState {
            case .none, .loading:
                HStack(spacing: 6) {
                    ProgressView()
                    Text("正在判断这个词在本句中的意思…").font(.callout).foregroundStyle(.secondary)
                }
            case let .result(result):
                if let sense = result.chosen {
                    if let label = label(for: sense, derivedFrom: result.derivedFrom) {
                        HStack(spacing: 6) {
                            badge(label)
                            Text(sense.headword).font(.headline)
                        }
                    }
                    if result.byReader && result.meaningZh.isEmpty {
                        if case let .failed(message) = model.overrideState {
                            Text("中文意思生成失败：\(message)").font(.caption).foregroundStyle(.red)
                        } else {
                            HStack(spacing: 6) {
                                ProgressView()
                                Text("正在生成这个义项的中文意思…").font(.callout).foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        Text(result.meaningZh).font(.title3.weight(.semibold)).textSelection(.enabled)
                    }
                    Text(sense.text + "（\(MWAPI.fullTitle(sense.source))）").font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                } else {
                    Text(result.unmatchedBanner)
                        .font(.callout).foregroundStyle(.secondary)
                    Text(result.meaningZh).font(.title3.weight(.semibold)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                if !result.sentenceZh.isEmpty {
                    Text("译：\(result.sentenceZh)").font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                if !model.senseCandidates.isEmpty { candidateList(result: result) }
            case let .failed(message):
                Text(message).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .onChange(of: model.sentenceContext) { showCandidates = false }
    }

    /// 短语, 派生自 or 原形 when the sense belongs to another headword than the word tapped ("saw" read as see).
    private func label(for sense: Sense, derivedFrom base: String?) -> String? {
        if sense.isPhrase { return "短语" }
        if let base, sense.headword.lowercased() == base { return "派生自" }
        if let context = model.sentenceContext, sense.headword.lowercased() != context.selected.lowercased() { return "原形" }
        return nil
    }

    /// The senses the model chose among; tapping one overrules it.
    private func candidateList(result: ContextResult) -> some View {
        let chosen = result.chosen
        return DisclosureGroup(result.candidateListTitle(count: model.senseCandidates.count), isExpanded: $showCandidates) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(model.senseCandidates) { sense in
                    Button { model.choose(sense) } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: sense == chosen ? "star.fill" : "circle").font(.system(size: 9))
                                .foregroundStyle(sense == chosen ? Color.orange : Color.secondary)
                            (Text(sense.headword + " ").bold() + Text(sense.partOfSpeech + "  ").italic() + Text(sense.text)
                             + Text("（\(MWAPI.fullTitle(sense.source))）").foregroundColor(.secondary))
                                .font(.footnote).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(sense == chosen)
                }
            }
            .padding(.top, 4)
        }
        .font(.callout)
    }

    // MARK: - Word and pronunciation

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(model.headword.isEmpty ? model.query : model.headword)
                    .font(.system(size: 30, weight: .semibold, design: .serif))
                    .textSelection(.enabled)
                if let historyRecorder {
                    ExtensionFavoriteButton(model: model, recorder: historyRecorder)
                } else if let store = model.history {
                    StoreFavoriteButton(model: model, store: store)
                }
                Spacer()
                if let url = model.mwPageURL {
                    Link(destination: url) { MWLogo() }.accessibilityLabel("在 Merriam-Webster 中打开")
                }
            }
            if let derived = model.derivedWord {
                Text("\(derived) 没有单独词条，收在 \(model.headword) 词条下（派生词）").font(.caption).foregroundStyle(.secondary)
            }
            if let ref = model.reference, ref.collinsStars > 0 || !ref.tags.isEmpty || ref.oxford3000 { badges(ref) }
            switch model.mwState {
            case .loading:
                HStack(spacing: 6) {
                    ProgressView()
                    Text("正在查询 Merriam-Webster…").font(.callout).foregroundStyle(.secondary)
                }
            case .found:
                ForEach(model.prons) { p in
                    HStack(spacing: 10) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(Color.accentColor)
                            .opacity(model.contextPronunciation?.id == p.id ? 1 : 0)
                            .accessibilityLabel("本句中的读音")
                            .accessibilityHidden(model.contextPronunciation?.id != p.id)
                        if !p.partOfSpeech.isEmpty {
                            Text(p.partOfSpeech).font(.caption.italic()).foregroundStyle(.secondary).frame(minWidth: 52, alignment: .leading)
                        }
                        if !p.transcription.isEmpty { Text("\\\(p.transcription)\\").font(.body) }
                        if let ipa = p.ipa, !ipa.isEmpty { Text("/\(ipa)/").font(.callout).foregroundStyle(.secondary) }
                        if let url = p.audioURL {
                            Button { model.play(url, word: p.headword) } label: { Image(systemName: "speaker.wave.2.fill").font(.title3) }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("播放发音")
                        }
                    }
                }
            case let .notFound(suggestions):
                Text("Merriam-Webster 中没有这个词").font(.callout).foregroundStyle(.secondary)
                if !suggestions.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack { ForEach(suggestions, id: \.self) { s in Button(s) { model.lookup(s) }.buttonStyle(.bordered) } }
                    }
                }
            case let .failed(message):
                Text(message).font(.callout).foregroundStyle(.red)
            case .idle, .skipped:
                EmptyView()
            }
        }
    }

    private func badges(_ ref: ECDictEntry) -> some View {
        HStack(spacing: 6) {
            if ref.collinsStars > 0 {
                Text(String(repeating: "★", count: ref.collinsStars) + String(repeating: "☆", count: 5 - ref.collinsStars))
                    .font(.caption).foregroundStyle(.orange)
            }
            if ref.oxford3000 { badge("牛津3000") }
            ForEach(ref.tags, id: \.self) { badge($0) }
        }
    }

    private func badge(_ text: String) -> some View {
        Text(text).font(.caption2).padding(.horizontal, 6).padding(.vertical, 2)
            .background(Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
    }

    // MARK: - Explanation

    private var explanation: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(model.grounding.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Text(model.engine).font(.caption2).foregroundStyle(.tertiary)
            }
            if let note = model.engineNote {
                Text(note).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if model.translation.isEmpty && model.translating {
                HStack(spacing: 6) {
                    ProgressView()
                    Text(model.engine.isEmpty ? "正在查词典…" : "\(model.engine) 生成中…").font(.callout).foregroundStyle(.secondary)
                }
            }
            if !model.translation.isEmpty {
                Text(Self.markdown(model.translation)).font(.body).lineSpacing(3).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = model.translationError {
                Text(error).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var localReference: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(model.sentenceContext == nil ? "本地词典" : "本地词典 · 常用释义")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(Array(model.localGlosses.enumerated()), id: \.offset) { _, gloss in
                Text(gloss).font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
    }

    // MARK: - The dictionaries' definitions

    private var definitions: some View {
        let names = model.definitionSources.map(\.name).joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 8) {
            DisclosureGroup("英文释义 · \(names)", isExpanded: $model.showEnglishDefinitions) {
                definitionList { Text("• \($0)") }
            }
            DisclosureGroup("中文参考 · 逐条翻译", isExpanded: $model.showDefinitionTranslations) {
                definitionList { def in
                    if let zh = model.definitionTranslations[def] { return Text("• \(zh)") }
                    return Text(model.translatingDefinitions ? "• …" : "").foregroundColor(.secondary)
                }
                if let error = model.definitionTranslationError { Text(error).font(.caption).foregroundStyle(.red) }
            }
        }
        .font(.callout)
    }

    private func definitionList(_ line: @escaping (String) -> Text) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(model.definitionSources) { source in
                ForEach(source.groups) { group in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(group.partOfSpeech).font(.caption.italic()).foregroundStyle(.secondary)
                        ForEach(Array(group.definitions.enumerated()), id: \.offset) { _, def in
                            line(def).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .textSelection(.enabled)
        .padding(.top, 4)
    }

    // MARK: - Hints

    private var keyHint: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("还没有填写 Merriam-Webster API key：没有读音和英文释义，仍可查看本地词典释义。key 免费申请。")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            if let openSettings {
                Button("去设置", action: openSettings).buttonStyle(.bordered)
            } else {
                Text("在 Dict App 的「设置」里填写。").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 10))
    }

    static func markdown(_ s: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: s, options: options)) ?? AttributedString(s)
    }
}

/// Stars the word of the current lookup once it is in 历史 (both pages keep a starred word).
struct StoreFavoriteButton: View {
    @ObservedObject var model: LookupModel
    @ObservedObject var store: HistoryStore

    var body: some View {
        if let id = model.historyID {
            let starred = store.entries.first { $0.id == id }?.isFavorite == true
            Button { store.setFavorite(id, !starred) } label: {
                Image(systemName: starred ? "star.fill" : "star").font(.title3).foregroundStyle(starred ? Color.yellow : Color.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(starred ? "取消收藏" : "收藏")
        }
    }
}

/// Never constructs HistoryStore, even before the first asynchronous receipt arrives.
struct ExtensionFavoriteButton: View {
    @ObservedObject var model: LookupModel
    @ObservedObject var recorder: PhoneHistoryRecorder

    var body: some View {
        if recorder.requestID == model.historyRequestID, recorder.entryID != nil {
            Button {
                let favorite = !recorder.isFavorite
                let requestID = model.historyRequestID
                Task { await recorder.setFavorite(favorite, for: requestID) }
            } label: {
                Image(systemName: recorder.isFavorite ? "star.fill" : "star")
                    .font(.title3).foregroundStyle(recorder.isFavorite ? Color.yellow : Color.secondary)
            }
            .buttonStyle(.borderless)
            .disabled(recorder.isSaving || !recorder.canToggleFavorite)
            .accessibilityLabel(recorder.isFavorite ? "取消收藏" : "收藏")
        }
    }
}

/// The Merriam-Webster logo, unmodified, in the variant for the current background, as the API terms require.
struct MWLogo: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let name = colorScheme == .dark ? "MWLogo-DarkBG" : "MWLogo-LightBG"
        if let url = Bundle.main.url(forResource: name, withExtension: "png"), let image = UIImage(contentsOfFile: url.path) {
            Image(uiImage: image).resizable().interpolation(.high).frame(width: 28, height: 28)
        }
    }
}
