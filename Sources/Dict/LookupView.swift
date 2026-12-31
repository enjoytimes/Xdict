import AppKit
import SwiftUI

struct LookupView: View {
    @ObservedObject var model: LookupModel
    @ObservedObject var layout = PanelLayout()
    @FocusState private var queryFocused: Bool
    /// The candidate list under 本句中的意思, closed by default.
    @State private var showCandidates = false
    @AppStorage(WordContrast.defaultsKey, store: AppDefaults.store) private var wordContrastEnabled = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("输入单词或句子，回车查询", text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($queryFocused)
                    .onSubmit { model.lookup(model.query) }
                Button { HistoryWindow.shared.show() } label: {
                    Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("历史与收藏")
            }

            // Everything below the search field scrolls, so expanded definitions never push content off screen.
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if model.needsAccessibility {
                        accessibilityHint
                    }
                    if model.missingMWKey {
                        keyHint
                    }

                    if model.sentenceContext != nil {
                        contextCard
                    } else if model.needsScreenRecording {
                        screenRecordingHint
                    } else if let note = model.captureNote {
                        Text(note).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    }

                    if model.mwState != .idle && WordContrast.isEligible(model.lookedUp) {
                        Divider()
                        pronunciationSection
                    }

                    if wordContrastEnabled && model.canShowWordContrast {
                        Divider()
                        wordContrastSection
                    }

                    if model.showsLocalReference {
                        Divider()
                        localReferenceSection
                    }

                    if model.sentenceContext != nil {
                        if model.mwState != .loading {
                            Divider()
                            ExpandableSection(title: "常用释义 · 全部常见意思", isExpanded: $model.showFullEntry) {
                                translationSection.padding(.top, 4)
                            }
                        }
                    } else if model.translating || !model.translation.isEmpty || model.translationError != nil {
                        Divider()
                        translationSection
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: layout.resultHeight)
        }
        .padding(14)
        .frame(width: 380, alignment: .leading)
        .onAppear { if model.query.isEmpty { queryFocused = true } }
        .onChange(of: wordContrastEnabled) { _, enabled in
            if !enabled {
                model.showWordContrast = false
                model.cancelContrast()
            }
        }
    }

    private var wordContrastSection: some View {
        ExpandableSection(title: "同义词与反义词对比", isExpanded: $model.showWordContrast) {
            VStack(alignment: .leading, spacing: 8) {
                switch model.contrastState {
                case .idle:
                    Text("展开后生成词义对比；若无合适对比会在这里说明。")
                        .font(.callout).foregroundStyle(.secondary)
                case .waiting:
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("正在等待词义确定…").font(.callout).foregroundStyle(.secondary)
                    }
                case .loading:
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(model.contrastEngine.isEmpty ? "正在生成近反义词对比…" : "\(model.contrastEngine) 生成中…")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                case let .result(contrast):
                    WordContrastView(contrast: contrast) { model.lookup($0) }
                case let .unavailable(message):
                    VStack(alignment: .leading, spacing: 6) {
                        Text(message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Button("重试") { model.retryContrast() }
                            .buttonStyle(.link)
                            .font(.caption)
                    }
                case let .failed(message):
                    VStack(alignment: .leading, spacing: 6) {
                        Text(message).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                        Button("重试") { model.retryContrast() }
                            .buttonStyle(.link)
                            .font(.caption)
                    }
                }
            }
            .padding(.top, 4)
        }
    }

    @ViewBuilder private var pronunciationSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(model.headword.isEmpty ? model.query : model.headword)
                    .font(.system(size: 22, weight: .semibold, design: .serif))
                    .textSelection(.enabled)
                Spacer()
                LookupFavoriteButton(model: model)
                if let url = model.mwPageURL {
                    Link(destination: url) {
                        HStack(spacing: 6) {
                            MWLogo()
                            Label("Merriam-Webster", systemImage: "arrow.up.right.square").font(.caption)
                        }
                    }
                    .help("在浏览器中打开")
                }
            }

            if let derived = model.derivedWord {
                Text("\(derived) 没有单独词条，收在 \(model.headword) 词条下（派生词）")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }

            if let ref = model.reference, ref.collinsStars > 0 || !ref.tags.isEmpty || ref.oxford3000 {
                referenceBadges(ref)
            }

            switch model.mwState {
            case .loading:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("正在查询 Merriam-Webster…").font(.callout).foregroundStyle(.secondary)
                }
            case .found:
                if let word = model.synthesizedWord {
                    SynthesizedWordRow(word: word, isContextReading: model.synthesizedIsContextReading) { model.speakSynthesized(word) }
                }
                if model.prons.isEmpty {
                    Text("没有找到发音").font(.callout).foregroundStyle(.secondary)
                }
                let contextPronID = model.contextPronunciation?.id
                ForEach(model.prons) { p in
                    let isContextPron = contextPronID == p.id
                    HStack(spacing: 8) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(Color.accentColor)
                            .opacity(isContextPron ? 1 : 0)
                            .accessibilityLabel(isContextPron ? "本句中的读音" : "")
                            .accessibilityHidden(!isContextPron)
                            .help(isContextPron ? "本句中的读音" : "")
                        if !p.partOfSpeech.isEmpty {
                            Text(p.partOfSpeech)
                                .font(.caption.italic())
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 56, alignment: .leading)
                        }
                        if !p.transcription.isEmpty {
                            Text("\\\(p.transcription)\\")
                                .font(.system(size: 14))
                                .textSelection(.enabled)
                        }
                        if let ipa = p.ipa, !ipa.isEmpty {
                            Text("/\(ipa)/")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .help("IPA（MW Learner's）")
                        }
                        if let url = p.audioURL {
                            Button { model.play(url, word: p.headword) } label: {
                                Image(systemName: "speaker.wave.2.fill")
                                    .foregroundStyle(Color.accentColor)
                            }
                            .buttonStyle(.plain)
                            .help("播放发音")
                        }
                    }
                }
                if !model.definitionSources.isEmpty {
                    englishDefinitions
                }
                if !model.definitionSources.isEmpty {
                    chineseDefinitions
                }
            case let .notFound(suggestions):
                if let word = model.synthesizedWord {
                    SynthesizedWordRow(word: word, isContextReading: model.synthesizedIsContextReading) { model.speakSynthesized(word) }
                }
                Text("Merriam-Webster 中没有这个词").font(.callout).foregroundStyle(.secondary)
                if !suggestions.isEmpty {
                    FlowRow(items: suggestions) { s in
                        Button(s) { model.lookup(s) }
                            .buttonStyle(.link)
                            .font(.callout)
                    }
                }
            case let .failed(message):
                if let word = model.synthesizedWord {
                    SynthesizedWordRow(word: word, isContextReading: model.synthesizedIsContextReading) { model.speakSynthesized(word) }
                }
                Text(message).font(.callout).foregroundStyle(.red)
            case .idle, .skipped:
                EmptyView()
            }
        }
    }

    private var localReferenceSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            badge("本地词典")
            Text("常用释义 · 未结合本句消歧")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(Array(model.localGlosses.enumerated()), id: \.offset) { _, gloss in
                Text(gloss).font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .textSelection(.enabled)
    }

    private func referenceBadges(_ ref: ECDictEntry) -> some View {
        let stars = min(max(ref.collinsStars, 0), 5)
        let starLabel = String(repeating: "★", count: stars) + String(repeating: "☆", count: 5 - stars)
        let labels = (stars > 0 ? [starLabel] : []) + (ref.oxford3000 ? ["牛津3000"] : []) + ref.tags
        return FlowRow(items: Array(Set(labels)).sorted()) { label in
            badge(label)
                .foregroundStyle(label == starLabel ? Color.orange : Color.primary)
                .help(label == starLabel ? "柯林斯词频：星越多越常用" : label)
        }
    }

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.caption2)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
    }

    private var englishDefinitions: some View {
        ExpandableSection(title: "英文释义 · " + MWAPI.fullTitle(model.definitionSources.map(\.name).joined(separator: " · ")),
                          isExpanded: $model.showEnglishDefinitions) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(model.definitionSources) { source in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(MWAPI.fullTitle(source.name)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        ForEach(source.groups) { group in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(group.partOfSpeech).font(.caption.italic()).foregroundStyle(.secondary)
                                    .frame(minWidth: 36, alignment: .leading)
                                VStack(alignment: .leading, spacing: 2) {
                                    ForEach(Array(group.definitions.enumerated()), id: \.offset) { _, def in
                                        // The sense the sentence uses is starred.
                                        let chosen = model.chosenSense?.text == def && model.chosenSense?.isPhrase == false
                                        Text("\(chosen ? "★" : "•") \(def)")
                                            .font(.system(size: 12, weight: chosen ? .semibold : .regular))
                                            .foregroundStyle(chosen ? Color.accentColor : Color.primary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .textSelection(.enabled)
            .padding(.top, 4)
        }
    }

    /// The MW definitions translated sense by sense. Translating costs a model request, so it runs only while
    /// this section is open; the open/closed state is remembered across lookups.
    private var chineseDefinitions: some View {
        ExpandableSection(title: "中文参考 · " + MWAPI.fullTitle(model.definitionSources.map(\.name).joined(separator: " · ")) + " 释义翻译",
                          isExpanded: $model.showDefinitionTranslations) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(model.definitionSources) { source in
                    ForEach(source.groups) { group in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(group.partOfSpeech).font(.caption.italic()).foregroundStyle(.secondary)
                                .frame(minWidth: 36, alignment: .leading)
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(Array(group.definitions.enumerated()), id: \.offset) { _, def in
                                    if let zh = model.definitionTranslations[def] {
                                        Text("• \(zh)").font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                                    } else if model.translatingDefinitions {
                                        Text("• …").font(.system(size: 12)).foregroundStyle(.tertiary)
                                    }
                                }
                            }
                        }
                    }
                }
                if model.translatingDefinitions {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("正在翻译英文释义…").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                if let error = model.definitionTranslationError {
                    Text(error).font(.caption2).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
            .textSelection(.enabled)
            .padding(.top, 4)
        }
    }

    /// Which sense the word carries in the sentence it was selected in.
    @ViewBuilder private var contextCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("本句中的意思").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                if let context = model.sentenceContext {
                    SpeakButton(text: context.sentence, onStart: { model.userStartedAudio() }).font(.system(size: 12))
                }
                Spacer()
                Text(model.contextEngine).font(.caption2).foregroundStyle(.tertiary)
            }
            if let note = model.contextNote {
                FallbackNotice(note: note)
            }
            if let context = model.sentenceContext {
                Text(highlighted(context))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            switch model.contextState {
            case .none, .loading:
                if !model.contextPreview.meaning.isEmpty {
                    Text(model.contextPreview.meaning).font(.system(size: 15, weight: .semibold)).textSelection(.enabled)
                }
                if !model.contextPreview.sentence.isEmpty {
                    Text("译：" + model.contextPreview.sentence).font(.system(size: 13)).textSelection(.enabled)
                }
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(model.contextPreview.isEmpty ? "正在判断这个词在本句中的意思…" : "正在生成…")
                        .font(.callout).foregroundStyle(.secondary)
                }
            case let .result(result):
                if let sense = result.chosen {
                    if sense.isPhrase {
                        HStack(spacing: 6) {
                            badge("短语")
                            Text(sense.headword).font(.system(size: 14, weight: .semibold))
                        }
                    } else if let base = result.derivedFrom, sense.headword.lowercased() == base {
                        // "regularization" is only listed under "regularize": say whose sense this is.
                        HStack(spacing: 6) {
                            badge("派生自")
                            Text(sense.headword).font(.system(size: 14, weight: .semibold))
                        }
                    } else if let context = model.sentenceContext,
                              sense.headword.lowercased() != context.selected.lowercased() {
                        // "saw" read as the past of see: name the word whose sense this is.
                        HStack(spacing: 6) {
                            badge("原形")
                            Text(sense.headword).font(.system(size: 14, weight: .semibold))
                        }
                    }
                    if result.byReader && result.meaningZh.isEmpty {
                        switch model.overrideState {
                        case let .failed(message):
                            Text("中文意思生成失败：\(message)").font(.caption).foregroundStyle(.red)
                                .fixedSize(horizontal: false, vertical: true)
                        default:
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("正在生成这个义项的中文意思…").font(.callout).foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        Text(result.meaningZh).font(.system(size: 15, weight: .semibold)).textSelection(.enabled)
                    }
                    Text(sense.text + "（\(MWAPI.fullTitle(sense.source))）")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                } else {
                    Text(result.unmatchedBanner)
                        .font(.callout).foregroundStyle(.secondary)
                    Text(result.meaningZh)
                        .font(.system(size: 15, weight: .semibold)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                if !result.sentenceZh.isEmpty {
                    Text("译：\(result.sentenceZh)")
                        .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                if !model.senseCandidates.isEmpty {
                    candidateList(result: result)
                }
            case let .failed(message):
                Text(message).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
        .onChange(of: model.sentenceContext) { showCandidates = false }
    }

    /// The senses the model chose among; clicking one overrules it.
    private func candidateList(result: ContextResult) -> some View {
        let chosen = result.chosen
        return ExpandableSection(title: result.candidateListTitle(count: model.senseCandidates.count),
                                 isExpanded: $showCandidates) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(model.senseCandidates) { sense in
                    Button { model.choose(sense) } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: sense == chosen ? "star.fill" : "circle")
                                .font(.system(size: 8)).foregroundStyle(sense == chosen ? Color.orange : Color.secondary)
                                .frame(width: 10)
                            (Text(sense.headword + " ").font(.system(size: 11, weight: .semibold))
                             + Text(sense.partOfSpeech + "  ").font(.system(size: 11).italic())
                             + Text(sense.text).font(.system(size: 11))
                             + Text("（\(MWAPI.fullTitle(sense.source))）").font(.system(size: 10)).foregroundColor(.secondary))
                                .fixedSize(horizontal: false, vertical: true)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(sense == chosen)
                }
            }
            .padding(.top, 2)
        }
    }

    /// The captured sentence with the selected occurrence emphasized.
    private func highlighted(_ context: SentenceContext) -> AttributedString {
        let ns = context.sentence as NSString
        var result = AttributedString(ns.substring(to: context.target.location))
        var word = AttributedString(context.selected)
        word.font = .system(size: 12, weight: .bold)
        word.foregroundColor = .primary
        result += word
        result += AttributedString(ns.substring(from: context.target.location + context.target.length))
        return result
    }

    @ViewBuilder private var translationSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(MWAPI.fullTitle(model.grounding.title)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .help(model.grounding.help)
                if let sentence = model.sentenceLookedUp {
                    SpeakButton(text: sentence, onStart: { model.userStartedAudio() }).font(.system(size: 12))
                }
                Spacer()
                Text(model.engine).font(.caption2).foregroundStyle(.tertiary)
            }
            if let note = model.engineNote {
                FallbackNotice(note: note)
            }
            if model.translation.isEmpty && model.translating {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(model.engine.isEmpty ? "正在查词典…" : "\(model.engine) 生成中…").font(.callout).foregroundStyle(.secondary)
                }
            }
            if !model.translation.isEmpty {
                Text(markdown(model.translation))
                    .font(.system(size: 13))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            // Shown under any text already received, so a cut-off answer is visibly marked rather than hidden.
            if let error = model.translationError {
                Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
        }
    }

    private var accessibilityHint: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("取词需要「辅助功能」权限。授权后重新按快捷键即可。")
                .font(.callout)
            Button("打开系统设置") {
                Selection.promptForAccessibility()
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    /// Kindle draws its pages as images: the word and its sentence are read from the screen, which needs permission.
    private var screenRecordingHint: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Kindle 这类 App 把文字画成图片，Xdict 要开启「屏幕录制」权限才能读出指针下的词和整句。截图只在本机识别；读出的词和句子会像 ⌥D 一样交给释义引擎，并记入历史。开启后重新打开 Xdict。")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            Button("打开系统设置") { ScreenText.openSettings() }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    /// An unconfigured optional capability, not a lookup error.
    private var keyHint: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Merriam-Webster 未配置：仍可使用本地词典与合成发音。配置免费 API key 后可启用 MW 录音与英文释义；本句词义需由释义模型判断。")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button("设置 API Key…") { SettingsWindow.shared.show() }
                Link("免费申请 key", destination: URL(string: "https://dictionaryapi.com/register/index")!)
                    .font(.callout)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func markdown(_ s: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: s, options: options)) ?? AttributedString(s)
    }
}

/// Simple wrapping row for spelling suggestions.
struct FlowRow<Item: Hashable, Content: View>: View {
    let items: [Item]
    let content: (Item) -> Content

    var body: some View {
        FlowLayout(spacing: 10) {
            ForEach(items, id: \.self) { content($0) }
        }
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(proposal: proposal, subviews: subviews)
        return CGSize(width: proposal.width ?? rows.width, height: rows.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = arrange(proposal: ProposedViewSize(width: bounds.width, height: nil), subviews: subviews)
        for (i, p) in rows.positions.enumerated() {
            subviews[i].place(at: CGPoint(x: bounds.minX + p.x, y: bounds.minY + p.y), proposal: .unspecified)
        }
    }

    private func arrange(proposal: ProposedViewSize, subviews: Subviews) -> (positions: [CGPoint], width: CGFloat, height: CGFloat) {
        let maxWidth = proposal.width ?? .infinity
        var positions: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, width: CGFloat = 0
        for sv in subviews {
            let size = sv.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing / 2
                rowHeight = 0
            }
            positions.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            width = max(width, x - spacing)
        }
        return (positions, width, y + rowHeight)
    }
}

/// A collapsible section whose whole header row toggles it, not only the small arrow.
struct ExpandableSection<Content: View>: View {
    let title: String
    @Binding var isExpanded: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 10)
                    Text(title).font(.caption)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary)
                .padding(.vertical, 4)
                // The full width, so the empty end of the row is part of the button too.
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if isExpanded { content() }
        }
    }
}

/// The Merriam-Webster logo, unmodified at an approved size (50 px: 25 pt on Retina), in the variant for the
/// current background, as the API terms require.
struct MWLogo: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let name = colorScheme == .dark ? "MWLogo-DarkBG" : "MWLogo-LightBG"
        if let url = Bundle.main.url(forResource: name, withExtension: "png"), let image = NSImage(contentsOf: url) {
            Image(nsImage: image).resizable().interpolation(.high).frame(width: 25, height: 25)
                .accessibilityLabel("Merriam-Webster")
        }
    }
}

private struct FallbackNotice: View {
    let note: String
    @AppStorage(FallbackReminders.neverKey, store: AppDefaults.store) private var never = false
    @AppStorage(FallbackReminders.untilKey, store: AppDefaults.store) private var until = 0.0

    var body: some View {
        // Re-evaluate at midnight even if this card stays open overnight.
        TimelineView(.periodic(from: .now, by: 60)) { timeline in
            if FallbackReminders.isVisible(never: never, until: until, now: timeline.date) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(note).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    Button("今天不再提醒") { FallbackReminders.silenceToday(in: AppDefaults.store) }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
                .font(.caption2)
            }
        }
    }
}

/// A word Merriam-Webster has no recording of (printed, kept), said by a synthesized voice: labeled as such in front
/// of the word, its speaker outlined where the dictionary's rows have filled ones, as it is not a recording.
struct SynthesizedWordRow: View {
    let word: String
    let isContextReading: Bool
    let speak: () -> Void
    @ObservedObject private var speaker = SentenceSpeaker.shared

    var body: some View {
        let mine = speaker.speaking == word
        HStack(spacing: 8) {
            Image(systemName: "play.fill")
                .font(.system(size: 8))
                .foregroundStyle(Color.accentColor)
                .opacity(isContextReading ? 1 : 0)
                .accessibilityHidden(!isContextReading)
                .help(isContextReading ? "本句中的读音" : "")
            // In the dictionary rows' part-of-speech column, so the words line up.
            Text("合成发音")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(minWidth: 56, alignment: .leading)
            Text(word)
                .font(.system(size: 14, design: .serif))
                .textSelection(.enabled)
            Button { mine ? speaker.stop() : speak() } label: {
                if mine && speaker.loading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: mine ? "stop.circle" : "speaker.wave.2")
                        .foregroundStyle(Color.accentColor)
                }
            }
            .buttonStyle(.plain)
            .help(mine ? "停止" : "合成发音（Microsoft Edge 朗读）：词典没有这个词形的录音")
            .accessibilityLabel(mine ? "停止合成发音" : "播放合成发音")
        }
    }
}

/// Observe the store as well as the lookup so stars update immediately across windows.
private struct LookupFavoriteButton: View {
    @ObservedObject var model: LookupModel
    @ObservedObject private var store = HistoryStore.shared

    var body: some View {
        if let id = model.historyID {
            let starred = store.entries.first { $0.id == id }?.isFavorite == true
            Button { store.setFavorite(id, !starred) } label: {
                Image(systemName: starred ? "star.fill" : "star")
                    .foregroundStyle(starred ? Color.yellow : Color.secondary)
            }
            .buttonStyle(.plain)
            .disabled(store.isReadOnly)
            .help(starred ? "取消收藏" : "收藏")
            .accessibilityLabel(starred ? "取消收藏" : "收藏")
        }
    }
}
