import Combine
import SwiftUI

/// Reviews use only the saved card snapshot and the local scheduler. In particular, there is no
/// SpeakButton here: its speech engines may make network requests, even for a saved sentence.
struct ReviewView: View {
    @ObservedObject var store: HistoryStore
    @State private var now = Date()
    @State private var activeID: UUID?
    @State private var revealed = false
    @State private var reviewed = 0
    @State private var canUndo = false
    private let clock = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    private var dueCards: [ReviewCard] { store.dueReviewCards(at: now) }
    private var current: ReviewCard? {
        let cards = dueCards
        return cards.first(where: { $0.id == activeID }) ?? cards.first
    }

    var body: some View {
        VStack(spacing: 18) {
            HStack {
                Text("今日复习").font(.title2.weight(.semibold))
                Spacer()
                Text("待复习 \(dueCards.count) 张").font(.callout).foregroundStyle(.secondary)
            }
            if let card = current {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        Text("回想高亮词在本句中的意思").font(.caption).foregroundStyle(.secondary)
                        Text(highlightedSentence(card))
                            .font(.system(size: 22, design: .serif)).lineSpacing(6)
                            .fixedSize(horizontal: false, vertical: true)
                        if revealed {
                            Divider()
                            Text(card.meaning).font(.title3.weight(.semibold))
                                .fixedSize(horizontal: false, vertical: true)
                            if !card.sentenceZh.isEmpty {
                                Text(card.sentenceZh).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(24)
                    .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                }
                if revealed {
                    ratingButtons(card)
                } else {
                    Button("显示释义 · 空格") { revealed = true }
                        .keyboardShortcut(.space, modifiers: [])
                        .buttonStyle(.borderedProminent)
                }
                HStack {
                    undoButton
                    Spacer()
                    Button("暂停此卡", systemImage: "pause.circle") { suspend(card) }
                        .disabled(store.isReadOnly)
                        .help("暂停后不再进入到期队列；不会删除原来的查词记录")
                }
            } else {
                Spacer()
                ContentUnavailableView(reviewed > 0 ? "今日复习已完成" : "还没有待复习卡片",
                                       systemImage: reviewed > 0 ? "checkmark.circle" : "rectangle.stack",
                                       description: Text(reviewed > 0
                                           ? "已复习 \(reviewed) 张。卡片再次到期时会出现在这里。"
                                           : "可在历史记录中点击加入复习。到期卡片会自动出现。"))
                undoButton
                Spacer()
            }
            Text("复习只使用本机保存的内容，不请求词典、模型或在线语音。")
                .font(.caption).foregroundStyle(.tertiary)
        }
        .padding(24)
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: current?.id) { revealed = false }
        .onReceive(clock) { now = $0 }
    }

    private var undoButton: some View {
        Button("撤销上次评分", systemImage: "arrow.uturn.backward") {
            guard let restored = store.undoLastReview() else { return }
            activeID = restored.id
            now = Date()
            revealed = false
            reviewed = max(0, reviewed - 1)
            canUndo = false
        }
        .disabled(!canUndo || store.isReadOnly)
    }

    private func ratingButtons(_ card: ReviewCard) -> some View {
        let previews = FSRS.preview(card.scheduling, now: now)
        return HStack(spacing: 10) {
            ForEach(FSRS.Rating.allCases, id: \.rawValue) { rating in
                Button {
                    guard store.submitReview(cardID: card.id, rating: rating, at: Date()) != nil else { return }
                    activeID = nil
                    revealed = false
                    reviewed += 1
                    canUndo = true
                    now = Date()
                } label: {
                    VStack(spacing: 4) {
                        Text("\(rating.rawValue) \(title(rating))").fontWeight(.semibold)
                        Text(previews[rating].map(intervalLabel) ?? "—").font(.caption)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .keyboardShortcut(KeyEquivalent(Character(String(rating.rawValue))), modifiers: [])
                .disabled(store.isReadOnly)
            }
        }
        .buttonStyle(.bordered)
    }

    private func suspend(_ card: ReviewCard) {
        store.setReviewCardSuspended(cardID: card.id, suspended: true)
        now = Date()
        // A failed save leaves the card in the queue and its answer on screen.
        if !store.dueReviewCards(at: now).contains(where: { $0.id == card.id }) {
            activeID = nil
            revealed = false
        }
    }

    private func title(_ rating: FSRS.Rating) -> String {
        switch rating {
        case .again: return "忘了"
        case .hard: return "困难"
        case .good: return "记得"
        case .easy: return "简单"
        }
    }

    private func intervalLabel(_ interval: TimeInterval) -> String {
        guard interval.isFinite, interval >= 0 else { return "—" }
        if interval < 60 { return "不到 1 分钟" }
        if interval < 3600 { return "\(Int((interval / 60).rounded())) 分钟" }
        if interval < 86400 { return "\(Int((interval / 3600).rounded())) 小时" }
        if interval < 86400 * 30 { return "\(Int((interval / 86400).rounded())) 天" }
        if interval < 86400 * 365 { return "\(Int((interval / (86400 * 30)).rounded())) 个月" }
        return String(format: "%.1f 年", interval / (86400 * 365))
    }

    private func highlightedSentence(_ card: ReviewCard) -> AttributedString {
        let length = (card.sentence as NSString).length
        guard card.targetLocation >= 0, card.targetLength > 0,
              card.targetLocation <= length, card.targetLength <= length - card.targetLocation,
              let range = Range(NSRange(location: card.targetLocation, length: card.targetLength), in: card.sentence)
        else { return AttributedString(card.sentence) }
        var result = AttributedString(String(card.sentence[..<range.lowerBound]))
        var target = AttributedString(String(card.sentence[range]))
        target.font = .system(size: 22, weight: .bold, design: .serif)
        target.foregroundColor = .accentColor
        result += target
        result += AttributedString(String(card.sentence[range.upperBound...]))
        return result
    }
}
