import SwiftUI

/// 历史 (every lookup, by day) or 收藏 (favorite words, once each). A favorite is on both; anything else only on 历史,
/// for the retention period after its last lookup or unstarring.
struct HistoryScreen: View {
    let favoritesOnly: Bool
    @ObservedObject private var store = HistoryStore.shared
    @ObservedObject private var setupState = PhoneSetup.state
    @State private var search = ""
    @State private var confirmClear = false

    var body: some View {
        NavigationStack {
            List {
                if let warning = setupState.warning {
                    Label(warning, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                }
                if let failure = store.failure {
                    Label(failure, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                }
                if favoritesOnly {
                    ForEach(store.favorites(matching: search)) { word in
                        NavigationLink { StoredEntryView(entryID: word.latest.id) } label: {
                            EntryRow(entry: word.latest, lookups: word.lookups)
                        }
                        .swipeActions { Button("取消收藏") { store.setFavorite(word.latest.id, false) }.tint(.orange) }
                    }
                } else {
                    ForEach(store.days(matching: search)) { day in
                        Section(Self.title(of: day.day, calendar: store.calendar)) {
                            ForEach(day.entries) { entry in
                                NavigationLink { StoredEntryView(entryID: entry.id) } label: { EntryRow(entry: entry, lookups: nil) }
                                    .swipeActions(edge: .trailing) {
                                        Button("删除", role: .destructive) { store.remove([entry.id]) }
                                    }
                                    .swipeActions(edge: .leading) {
                                        Button(entry.isFavorite ? "取消收藏" : "收藏") { store.setFavorite(entry.id, !entry.isFavorite) }
                                            .tint(.yellow)
                                    }
                            }
                        }
                    }
                }
            }
            .overlay { if setupState.warning == nil { emptyState } }
            .searchable(text: $search, prompt: "搜索单词、句子或释义")
            .navigationTitle(favoritesOnly ? "收藏" : "历史")
            .toolbar {
                if !favoritesOnly {
                    Button("清空", role: .destructive) { confirmClear = true }
                        .disabled(!store.entries.contains { !$0.isFavorite })
                }
            }
            .confirmationDialog("清空历史？", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("清空", role: .destructive) { store.clearHistory() }
            } message: {
                Text("删除所有没有收藏的记录，收藏的词会保留。")
            }
            .refreshable { store.reload() }
        }
    }

    @ViewBuilder private var emptyState: some View {
        if favoritesOnly && store.favorites(matching: "").isEmpty {
            ContentUnavailableView("还没有收藏", systemImage: "star", description: Text("在查词卡片或历史里点 ☆ 收藏。收藏的词会一直保留。"))
        } else if !favoritesOnly && store.entries.isEmpty {
            ContentUnavailableView("还没有查过词", systemImage: "clock", description: Text("在查词页输入，或在其他 App 里选中文字 → 共享 → Dict 查词。"))
        }
    }

    /// 今天, 昨天, or the date: "10月3日 星期五", with the year when it isn't this year.
    static func title(of day: Date, now: Date = Date(), calendar: Calendar) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return "今天" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(day, inSameDayAs: yesterday) { return "昨天" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = calendar
        let sameYear = calendar.component(.year, from: day) == calendar.component(.year, from: now)
        formatter.dateFormat = sameYear ? "M月d日 EEEE" : "yyyy年M月d日 EEEE"
        return formatter.string(from: day)
    }
}

private struct EntryRow: View {
    let entry: HistoryEntry
    /// The favorites page: every lookup of the word.
    let lookups: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(entry.query).font(.headline)
                if lookups == nil && entry.isFavorite { Image(systemName: "star.fill").font(.caption).foregroundStyle(.yellow) }
                if let lookups, lookups > 1 { Text("查过 \(lookups) 次").font(.caption2).foregroundStyle(.secondary) }
                else if lookups == nil, entry.count > 1 { Text("×\(entry.count)").font(.caption2).foregroundStyle(.secondary) }
            }
            if !entry.summary.isEmpty { Text(entry.summary).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
            if let sentence = entry.context?.sentence { Text(sentence).font(.caption).foregroundStyle(.tertiary).lineLimit(1) }
        }
    }
}

/// What the card showed for a stored entry, from the record alone: nothing here asks a dictionary or a model again.
struct StoredEntryView: View {
    let entryID: UUID
    @ObservedObject private var store = HistoryStore.shared
    @State private var showEnglish = false
    @State private var showChinese = false

    var body: some View {
        if let entry = store.entries.first(where: { $0.id == entryID }) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(entry.title).font(.system(size: 30, weight: .semibold, design: .serif)).textSelection(.enabled)
                        Button { store.setFavorite(entry.id, !entry.isFavorite) } label: {
                            Image(systemName: entry.isFavorite ? "star.fill" : "star").font(.title3)
                                .foregroundStyle(entry.isFavorite ? Color.yellow : Color.secondary)
                        }
                        .buttonStyle(.borderless)
                    }
                    ForEach(entry.prons, id: \.self) { p in
                        HStack(spacing: 10) {
                            if !p.partOfSpeech.isEmpty { Text(p.partOfSpeech).font(.caption.italic()).foregroundStyle(.secondary) }
                            if !p.transcription.isEmpty { Text("\\\(p.transcription)\\") }
                            if let ipa = p.ipa, !ipa.isEmpty { Text("/\(ipa)/").foregroundStyle(.secondary) }
                            if let url = p.audioURL {
                                Button { WordAudio.shared.play(url, word: p.headword ?? entry.title) } label: { Image(systemName: "speaker.wave.2.fill") }
                                    .buttonStyle(.borderless)
                            }
                        }
                    }
                    if let context = entry.context, context.isAnswered {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("本句中的意思").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                SpeakButton(text: context.sentence)
                            }
                            Text(context.sentence).font(.callout).foregroundStyle(.secondary)
                            Text(context.meaningZh).font(.title3.weight(.semibold))
                            if !context.sentenceZh.isEmpty { Text("译：\(context.sentenceZh)").font(.callout) }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                    }
                    if !entry.explanation.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(entry.explanationTitle).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                Spacer()
                                Text(entry.engine).font(.caption2).foregroundStyle(.tertiary)
                            }
                            Text(CardView.markdown(entry.explanation)).lineSpacing(3).textSelection(.enabled)
                        }
                    }
                    if !entry.definitions.isEmpty {
                        DisclosureGroup("英文释义", isExpanded: $showEnglish) { definitions(entry) { "• \($0)" } }
                        if !entry.definitionTranslations.isEmpty {
                            DisclosureGroup("中文参考", isExpanded: $showChinese) {
                                definitions(entry) { "• \(entry.definitionTranslations[$0] ?? "（缺失）")" }
                            }
                        }
                    }
                    let others = store.entries.filter { $0.wordKey == entry.wordKey && $0.id != entry.id }
                    if !others.isEmpty {
                        Text("这个词的其他记录（\(others.count)）").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        ForEach(others) { other in
                            NavigationLink { StoredEntryView(entryID: other.id) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    if let sentence = other.context?.sentence { Text(sentence).font(.callout).lineLimit(2) }
                                    if !other.summary.isEmpty { Text(other.summary).font(.callout).foregroundStyle(.secondary) }
                                }
                            }
                        }
                    }
                }
                .padding()
            }
            .navigationBarTitleDisplayMode(.inline)
        } else {
            ContentUnavailableView("这条记录已删除", systemImage: "trash")
        }
    }

    private func definitions(_ entry: HistoryEntry, _ line: @escaping (String) -> String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(entry.definitions) { source in
                ForEach(source.groups) { group in
                    Text(group.partOfSpeech).font(.caption.italic()).foregroundStyle(.secondary)
                    ForEach(Array(group.definitions.enumerated()), id: \.offset) { _, def in Text(line(def)).font(.subheadline) }
                }
            }
        }
        .textSelection(.enabled)
    }
}
