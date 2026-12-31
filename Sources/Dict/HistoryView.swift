import AppKit
import Combine
import SwiftUI

/// The main window: 历史, every lookup by day; 收藏, favorite words once each; 今日复习, due saved cards.
/// A favorite is on both pages; anything else only on 历史, and only for 90 days after its last lookup.
///
/// The Chinese (the meaning, in the sentence or in general, and the sentence's translation) is hidden, to recall the
/// word from the sentence first: the eye beside the word shows it for that entry, the one in the toolbar for all.
struct HistoryView: View {
    enum Page: Hashable { case history, favorites, review }

    @ObservedObject var store: HistoryStore
    let play: (URL, String) -> Void
    /// Looks the entry up again in the popup.
    let lookUp: (HistoryEntry) -> Void
    @State private var page: Page
    @State private var selection: Set<UUID> = []
    @State private var search = ""
    @State private var confirmClear = false
    @State private var visibility: MeaningVisibility
    @State private var reviewNow = Date()
    private let reviewClock = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    init(store: HistoryStore, page: Page = .history, visibility: MeaningVisibility = .init(), play: @escaping (URL) -> Void,
         lookUp: @escaping (HistoryEntry) -> Void) {
        self.init(store: store, page: page, visibility: visibility, play: { url, _ in play(url) }, lookUp: lookUp)
    }

    init(store: HistoryStore, page: Page = .history, visibility: MeaningVisibility = .init(), play: @escaping (URL, String) -> Void,
         lookUp: @escaping (HistoryEntry) -> Void) {
        self.store = store
        self.play = play
        self.lookUp = lookUp
        _page = State(initialValue: page)
        _visibility = State(initialValue: visibility)
    }

    var body: some View {
        NavigationSplitView {
            Group {
                switch page {
                case .history: historyList
                case .favorites: favoritesList
                case .review:
                    VStack(alignment: .leading, spacing: 10) {
                        Label("今日复习", systemImage: "rectangle.stack")
                            .font(.headline)
                        Text("到期 \(store.dueReviewCards(at: reviewNow).count) 张")
                            .foregroundStyle(.secondary)
                        Text("先回想句中词义，再显示答案并评分。\n空格显示答案，1–4 选择评分。")
                            .font(.callout).foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding()
                }
            }
            .safeAreaInset(edge: .top) { pagePicker }
            .safeAreaInset(edge: .bottom) { failureNote }
            .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 360)
        } detail: {
            detail
        }
        .searchable(text: $search, placement: .sidebar, prompt: "搜索单词、句子或释义")
        .navigationSubtitle(subtitle)
        .toolbar {
            if page != .review {
                ToolbarItem {
                    Button { visibility.toggleAll() } label: {
                        Label("全部词条的中文", systemImage: MeaningVisibility.eye(shown: visibility.showsAll))
                    }
                    .help(visibility.showsAll ? "全部词条的中文已显示，点按隐藏" : "全部词条的中文已隐藏，点按显示")
                }
            }
            if page == .history {
                ToolbarItem {
                    Button { confirmClear = true } label: { Label("清空历史", systemImage: "trash") }
                        .help("清空历史页里没有收藏的词；收藏的词会保留")
                        .disabled(store.isReadOnly || !store.entries.contains { !$0.isFavorite } && store.unreadable == 0)
                }
            }
        }
        .confirmationDialog("清空历史？", isPresented: $confirmClear) {
            Button("清空", role: .destructive) {
                store.clearHistory()
                keepSelectionToEntries()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(clearMessage)
        }
        .onChange(of: page) { selectFirst() }
        .onAppear { if selection.isEmpty { selectFirst() } }
        .onReceive(reviewClock) { reviewNow = $0 }
        .frame(minWidth: 640, minHeight: 420)
    }

    private var pagePicker: some View {
        Picker("页面", selection: $page) {
            Text("全部").tag(Page.history)
            Text("收藏").tag(Page.favorites)
            let dueCount = store.dueReviewCards(at: reviewNow).count
            Text(dueCount > 0 ? "今日复习 \(dueCount)" : "今日复习").tag(Page.review)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    // MARK: - 历史

    private var historyList: some View {
        let days = store.days(matching: search)
        return List(selection: $selection) {
            ForEach(days) { day in
                Section(Self.title(of: day.day, calendar: store.calendar)) {
                    ForEach(day.entries) { entry in
                        HistoryRow(entry: entry, showsChinese: visibility.shows(entry.id))
                            .tag(entry.id)
                            .contextMenu {
                                Button("重新查询") { lookUp(entry) }
                                reviewEnrollment(entry)
                                Button(entry.isFavorite ? "取消收藏" : "收藏") { store.setFavorite(entry.id, !entry.isFavorite) }
                                    .disabled(store.isReadOnly)
                                Button("删除", role: .destructive) { delete(selection.contains(entry.id) ? selection : [entry.id]) }
                                    .disabled(store.isReadOnly)
                            }
                    }
                }
            }
        }
        .overlay {
            if store.entries.isEmpty {
                ContentUnavailableView("还没有查过词", systemImage: "clock",
                                       description: Text("选中文字按 ⌥D 查词，查过的词会记在这里。"))
            } else if days.isEmpty {
                ContentUnavailableView.search(text: search)
            }
        }
        .onDeleteCommand { if !store.isReadOnly { delete(selection) } }
    }

    // MARK: - 收藏

    private var favoritesList: some View {
        let words = store.favorites(matching: search)
        return List(selection: $selection) {
            ForEach(words) { word in
                HistoryRow(entry: word.latest, lookups: word.lookups, showsTime: false, showsChinese: visibility.shows(word.latest.id))
                    .tag(word.latest.id)
                    .contextMenu {
                        Button("重新查询") { lookUp(word.latest) }
                        reviewEnrollment(word.latest)
                        Button("取消收藏") { unfavorite(selection.contains(word.latest.id) ? selection : [word.latest.id]) }
                            .disabled(store.isReadOnly)
                    }
            }
        }
        .overlay {
            if !store.entries.contains(where: \.isFavorite) {
                ContentUnavailableView("还没有收藏", systemImage: "star",
                                       description: Text("在历史里点词条旁的 ☆ 收藏。收藏的词会一直保留，不会在 \(store.retentionDays) 天后删除。"))
            } else if words.isEmpty {
                ContentUnavailableView.search(text: search)
            }
        }
        // Here ⌫ takes a word off this page; it stays in 历史.
        .onDeleteCommand { if !store.isReadOnly { unfavorite(selection) } }
    }

    // MARK: - Detail

    @ViewBuilder private var detail: some View {
        if page == .review {
            ReviewView(store: store)
        } else if selection.count == 1, let id = selection.first, let entry = store.entries.first(where: { $0.id == id }) {
            let others = store.entries.filter { $0.wordKey == entry.wordKey && $0.id != entry.id }
            HistoryDetail(entry: entry, lookups: store.lookupCount(of: entry), others: others, canChange: !store.isReadOnly,
                          showsChinese: visibility.shows, toggleChinese: { visibility.toggle(entry.id) },
                          play: play, lookUp: { lookUp(entry) }, toggleFavorite: { store.setFavorite(entry.id, !entry.isFavorite) },
                          select: { selection = [$0] },
                          isEnrolled: store.isEnrolledForReview(entry),
                          enroll: { _ = store.enrollReviewCard(from: entry) })
                .id(entry.id)
        } else if selection.count > 1 {
            ContentUnavailableView {
                Text("已选择 \(selection.count) 个词")
            } actions: {
                if page == .history {
                    Button("删除", role: .destructive) { delete(selection) }.disabled(store.isReadOnly)
                } else {
                    Button("取消收藏") { unfavorite(selection) }.disabled(store.isReadOnly)
                }
            }
        } else {
            ContentUnavailableView("选择一个词", systemImage: "character.book.closed")
        }
    }

    @ViewBuilder private var failureNote: some View {
        if let failure = store.failure {
            Label(failure, systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.bar)
        }
    }

    private var subtitle: String {
        switch page {
        case .history:
            return store.entries.isEmpty ? "" : "共 \(store.entries.count) 条 · 未收藏的词 \(store.retentionDays) 天后删除"
        case .favorites:
            let count = store.favorites(matching: "").count
            return count == 0 ? "" : "共 \(count) 个词"
        case .review:
            return "今日到期 \(store.dueReviewCards(at: reviewNow).count) 张 · 离线复习"
        }
    }

    private var clearMessage: String {
        let dropped = store.entries.filter { !$0.isFavorite }.count
        let kept = store.favorites(matching: "").count
        return "删除 \(dropped) 条没有收藏的记录" + (store.unreadable > 0 ? "和 \(store.unreadable) 条无法读取的记录" : "")
            + (kept > 0 ? "，收藏的 \(kept) 个词会保留" : "") + "。删除后无法恢复。"
    }

    @ViewBuilder private func reviewEnrollment(_ entry: HistoryEntry) -> some View {
        if entry.reviewMeaning != nil {
            Button(store.isEnrolledForReview(entry) ? "已加入复习" : "加入复习") {
                _ = store.enrollReviewCard(from: entry)
            }
            .disabled(store.isReadOnly || store.isEnrolledForReview(entry))
        }
    }

    private func delete(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        store.remove(ids)
        keepSelectionToEntries()
    }

    /// Takes the selected words off the favorites page; their entries stay in 历史 under the 90-day limit.
    private func unfavorite(_ ids: Set<UUID>) {
        for id in ids { store.setFavorite(id, false) }
        selectFirst()
    }

    /// A delete that didn't reach the file leaves its entries, and they stay selected.
    private func keepSelectionToEntries() {
        let ids = Set(store.entries.map(\.id))
        selection = selection.filter(ids.contains)
    }

    private func selectFirst() {
        guard page != .review else { selection = []; return }
        let first = page == .history ? store.days(matching: search).first?.entries.first : store.favorites(matching: search).first?.latest
        selection = first.map { [$0.id] } ?? []
    }

    /// 今天, 昨天, or the date: "10月3日 星期五", with the year when it isn't this year.
    static func title(of day: Date, now: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return "今天" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(day, inSameDayAs: yesterday) { return "昨天" }
        let sameYear = calendar.component(.year, from: day) == calendar.component(.year, from: now)
        return format(day, sameYear ? "M月d日 EEEE" : "yyyy年M月d日 EEEE", calendar: calendar)
    }

    /// Dates in Chinese whatever the system language, like the rest of the window.
    static func format(_ date: Date, _ pattern: String, calendar: Calendar = .autoupdatingCurrent) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
}

/// One row: an entry on the history page, or (with `lookups`) a favorite word, shown by its newest entry.
private struct HistoryRow: View {
    let entry: HistoryEntry
    /// The favorites page: every lookup of the word, on any day.
    var lookups: Int?
    var showsTime = true
    /// The entry's Chinese, shown by its eye in the detail or the toolbar's.
    var showsChinese: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(entry.query).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                if let lookups {
                    if lookups > 1 { Text("查过 \(lookups) 次").font(.caption2).foregroundStyle(.secondary) }
                } else {
                    if entry.isFavorite {
                        Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow).help("已收藏")
                    }
                    if entry.count > 1 {
                        Text("×\(entry.count)").font(.caption2).foregroundStyle(.secondary).help("这一天查了 \(entry.count) 次")
                    }
                }
                Spacer(minLength: 4)
                Text(HistoryView.format(entry.date, showsTime ? "HH:mm" : "M月d日")).font(.caption2).foregroundStyle(.tertiary)
            }
            if let context = entry.context {
                Text(highlighted(context, size: 11)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            if showsChinese {
                let summary = entry.summary
                if !summary.isEmpty { Text(summary).font(.caption).lineLimit(2) }
                if let translation = entry.context?.sentenceZh, !translation.isEmpty {
                    Text(translation).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// What the popup showed for the entry, from the record alone: nothing here makes a request except 🔊.
private struct HistoryDetail: View {
    let entry: HistoryEntry
    let lookups: Int
    /// The word's other entries (other days and sentences), newest first.
    let others: [HistoryEntry]
    /// False for a file from a newer Dict, which is only shown.
    let canChange: Bool
    /// Whether an entry (this one or one of `others`) shows its Chinese.
    let showsChinese: (UUID) -> Bool
    let toggleChinese: () -> Void
    let play: (URL, String) -> Void
    let lookUp: () -> Void
    let toggleFavorite: () -> Void
    /// Shows another entry of the word.
    let select: (UUID) -> Void
    let isEnrolled: Bool
    let enroll: () -> Void
    @State private var showEnglish = false
    @State private var showChinese = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                if entry.reviewMeaning != nil {
                    Button(action: enroll) {
                        Label(isEnrolled ? "已加入复习" : "加入复习",
                              systemImage: isEnrolled ? "checkmark.rectangle.stack" : "rectangle.stack.badge.plus")
                    }
                    .disabled(!canChange || isEnrolled)
                    .help("保存本句、目标词和释义，用于本机离线复习；与收藏相互独立")
                }
                if let context = entry.context { contextCard(context) }
                if !entry.explanation.isEmpty, showsChinese(entry.id) {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(MWAPI.fullTitle(entry.explanationTitle)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            Spacer()
                            Text(entry.engine).font(.caption2).foregroundStyle(.tertiary)
                        }
                        Text(markdown(entry.explanation))
                            .font(.system(size: 13)).lineSpacing(3).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if !entry.definitions.isEmpty {
                    Divider()
                    definitions
                }
                if !others.isEmpty {
                    Divider()
                    otherEntries
                }
            }
            .padding(20)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(entry.title).font(.system(size: 26, weight: .semibold, design: .serif)).textSelection(.enabled)
                Button(action: toggleFavorite) {
                    Image(systemName: entry.isFavorite ? "star.fill" : "star")
                        .font(.system(size: 17)).foregroundStyle(entry.isFavorite ? Color.yellow : Color.secondary)
                }
                .buttonStyle(.plain)
                .disabled(!canChange)
                .help(entry.isFavorite ? "取消收藏" : "收藏：收藏的词不会在 \(HistorySettings.retentionDays) 天后删除")
                if entry.hasChinese {
                    let shown = showsChinese(entry.id)
                    Button(action: toggleChinese) {
                        Image(systemName: MeaningVisibility.eye(shown: shown)).font(.system(size: 15)).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(shown ? "中文已显示，点按隐藏" : "中文已隐藏，点按显示句中的意思、句子的译文和常用释义")
                }
                Spacer()
                Button(action: lookUp) { Label("重新查询", systemImage: "arrow.clockwise") }
                    .help("在查词弹窗中重新查询（会再次请求词典和模型）")
                if let url = MerriamWebster.pageURL(for: entry.title) {
                    Link(destination: url) { Label("Merriam-Webster", systemImage: "arrow.up.right.square") }
                        .font(.caption).help("在浏览器中打开")
                }
            }
            if let derived = entry.derivedWord {
                Text("\(derived) 没有单独词条，收在 \(entry.headword) 词条下（派生词）").font(.caption).foregroundStyle(.secondary)
            }
            if Reference.current.providesBadges, let ref = Reference.current.resolve(entry.query).entry, ref.collinsStars > 0 || !ref.tags.isEmpty || ref.oxford3000 {
                HStack(spacing: 6) {
                    if ref.collinsStars > 0 {
                        Text(String(repeating: "★", count: ref.collinsStars) + String(repeating: "☆", count: 5 - ref.collinsStars))
                            .font(.caption).foregroundStyle(.orange).help("柯林斯词频：星越多越常用")
                    }
                    if ref.oxford3000 { badge("牛津3000") }
                    ForEach(ref.tags, id: \.self) { badge($0) }
                }
            }
            ForEach(entry.prons, id: \.self) { p in
                HStack(spacing: 8) {
                    if !p.partOfSpeech.isEmpty {
                        Text(p.partOfSpeech).font(.caption.italic()).foregroundStyle(.secondary).frame(minWidth: 56, alignment: .leading)
                    }
                    if !p.transcription.isEmpty { Text("\\\(p.transcription)\\").font(.system(size: 14)).textSelection(.enabled) }
                    if let ipa = p.ipa, !ipa.isEmpty {
                        Text("/\(ipa)/").font(.system(size: 13)).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    if let url = p.audioURL {
                        Button { play(url, p.headword ?? entry.title) } label: {
                            Image(systemName: "speaker.wave.2.fill").foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain).help("播放发音")
                    }
                }
            }
            Text(lookedUpLine).font(.caption).foregroundStyle(.tertiary)
        }
    }

    private var lookedUpLine: String {
        let when = HistoryView.format(entry.date, "yyyy年M月d日 HH:mm")
        return lookups > 1 ? "最近一次查询：\(when) · 共查过 \(lookups) 次" : "查询时间：\(when)"
    }

    /// Where else the word was looked up: the sentence and its meaning there, or the general meaning.
    private var otherEntries: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("这个词的其他记录（\(others.count)）").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(others) { other in
                Button { select(other.id) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(HistoryView.format(other.date, "yyyy年M月d日 HH:mm")).font(.caption2).foregroundStyle(.tertiary)
                            if other.count > 1 { Text("×\(other.count)").font(.caption2).foregroundStyle(.tertiary) }
                        }
                        if let context = other.context {
                            Text(highlighted(context, size: 12)).font(.system(size: 12)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        let summary = other.summary
                        if !summary.isEmpty, showsChinese(other.id) {
                            Text(summary).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("查看这条记录")
            }
        }
    }

    private func contextCard(_ context: HistoryEntry.Context) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("本句中的意思").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                SpeakButton(text: context.sentenceContext.sentence).font(.system(size: 12))
            }
            Text(highlighted(context, size: 13)).font(.system(size: 13)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            if let sense = context.sense {
                if sense.isPhrase || sense.headword.lowercased() != context.sentenceContext.selected.lowercased() {
                    HStack(spacing: 6) {
                        badge(sense.isPhrase ? "短语" : "原形")
                        Text(sense.headword).font(.system(size: 14, weight: .semibold))
                    }
                }
            }
            // With nothing to hide (no 👁), what there is shows: 当时没有得到….
            if showsChinese(entry.id) || !entry.hasChinese { meaning(context) }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
    }

    /// What the word meant in the sentence, and the sentence in Chinese: hidden until asked.
    @ViewBuilder private func meaning(_ context: HistoryEntry.Context) -> some View {
        if context.sense == nil, let note = context.note {
            Text(note).font(.callout).foregroundStyle(.secondary)
        }
        if context.isAnswered {
            Text(context.meaningZh).font(.system(size: 16, weight: .semibold)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text("当时没有得到这个词在本句中的意思").font(.callout).foregroundStyle(.secondary)
        }
        if let sense = context.sense {
            Text(sense.text + "（\(MWAPI.fullTitle(sense.source))）" + (context.byReader ? " · 你选的义项" : ""))
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        if !context.sentenceZh.isEmpty {
            Text("译：\(context.sentenceZh)").font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }

    private var definitions: some View {
        let names = MWAPI.fullTitle(entry.definitions.map(\.name).joined(separator: " · "))
        return VStack(alignment: .leading, spacing: 4) {
            ExpandableSection(title: "英文释义 · " + names, isExpanded: $showEnglish) {
                definitionList { def in
                    let chosen = entry.context?.sense.map { !$0.isPhrase && $0.text == def } ?? false
                    return Text("\(chosen ? "★" : "•") \(def)")
                        .font(.system(size: 12, weight: chosen ? .semibold : .regular))
                        .foregroundStyle(chosen ? Color.accentColor : Color.primary)
                }
            }
            if !entry.definitionTranslations.isEmpty {
                ExpandableSection(title: "中文参考 · " + names + " 释义翻译", isExpanded: $showChinese) {
                    definitionList { def in
                        Text("• \(entry.definitionTranslations[def] ?? "（缺失）")").font(.system(size: 12))
                    }
                }
            }
        }
    }

    private func definitionList(_ line: @escaping (String) -> Text) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(entry.definitions) { source in
                ForEach(source.groups) { group in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(group.partOfSpeech).font(.caption.italic()).foregroundStyle(.secondary).frame(minWidth: 36, alignment: .leading)
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(group.definitions.enumerated()), id: \.offset) { _, def in
                                line(def).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }
        }
        .textSelection(.enabled)
        .padding(.top, 4)
    }

    private func badge(_ text: String) -> some View {
        Text(text).font(.caption2).padding(.horizontal, 5).padding(.vertical, 1)
            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
    }

    private func markdown(_ s: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: s, options: options)) ?? AttributedString(s)
    }
}

/// The sentence with the word looked up in it in bold, at `size`.
private func highlighted(_ context: HistoryEntry.Context, size: CGFloat) -> AttributedString {
    let ns = context.sentence as NSString
    let range = NSRange(location: context.location, length: context.length)
    guard range.location >= 0, NSMaxRange(range) <= ns.length else { return AttributedString(context.sentence) }
    var result = AttributedString(ns.substring(to: range.location))
    var word = AttributedString(ns.substring(with: range))
    word.font = .system(size: size, weight: .bold)
    word.foregroundColor = .primary
    result += word
    result += AttributedString(ns.substring(from: NSMaxRange(range)))
    return result
}

/// Which entries show their Chinese: none until the reader opens one (the eye in the detail) or all (the toolbar's).
/// The entry's eye then flips it against what the toolbar's set; the toolbar's sets every entry again.
struct MeaningVisibility: Equatable {
    private(set) var showsAll = false
    /// Entries the eye flipped, against `showsAll`.
    private var flipped: Set<UUID> = []

    func shows(_ id: UUID) -> Bool { showsAll != flipped.contains(id) }

    /// An eye shows what is shown now, open or struck through, not what a click would do.
    static func eye(shown: Bool) -> String { shown ? "eye" : "eye.slash" }

    mutating func toggle(_ id: UUID) { flipped.formSymmetricDifference([id]) }

    mutating func toggleAll() {
        showsAll.toggle()
        flipped = []
    }
}

/// The history window, opened from the menu bar, the popup, or by opening Dict.app again.
@MainActor
final class HistoryWindow {
    static let shared = HistoryWindow()
    /// Looks an entry up again in the popup; set by the app delegate.
    var lookUp: (HistoryEntry) -> Void = { _ in }
    private var window: NSWindow?

    func show() {
        if window == nil {
            let view = HistoryView(store: .shared, play: { url, word in WordAudio.shared.play(url, word: word) },
                                   lookUp: { [weak self] entry in self?.lookUp(entry) })
            let w = NSWindow(contentViewController: NSHostingController(rootView: view))
            w.title = "Xdict"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            w.isReleasedWhenClosed = false
            w.setContentSize(NSSize(width: 860, height: 560))
            if !w.setFrameUsingName("DictHistoryWindow") { w.center() }
            w.setFrameAutosaveName("DictHistoryWindow")
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

}
