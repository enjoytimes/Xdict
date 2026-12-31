import SwiftUI

/// A shared or pasted sentence with its English words tappable: a tap looks the word up in this sentence (本句中的
/// 意思); 整句翻译 goes back to translating the whole of it.
struct SentencePicker: View {
    let text: String
    @ObservedObject var model: LookupModel
    @State private var chosen: Int?

    var body: some View {
        let words = SentenceWords.words(in: text)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(chosen == nil ? "点句中的词，看它在本句中的意思" : "点其他词，或看整句翻译").font(.caption).foregroundStyle(.secondary)
                Spacer()
                SpeakButton(text: text, onStart: { model.userStartedAudio() })
                if chosen != nil {
                    Button("整句翻译") {
                        chosen = nil
                        model.lookup(text)
                    }
                    .font(.caption).buttonStyle(.bordered)
                }
            }
            Text(attributed(words)).font(.title3).lineSpacing(5).fixedSize(horizontal: false, vertical: true)
                .environment(\.openURL, OpenURLAction { url in
                    guard let i = Int(url.host() ?? ""), words.indices.contains(i) else { return .discarded }
                    pick(words[i], at: i)
                    return .handled
                })
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .onChange(of: text) { chosen = nil }
    }

    private func pick(_ word: SentenceWords.Word, at index: Int) {
        chosen = index
        // A sentence that can't be cut around the word (it runs across a line the cutter won't join) is passed whole.
        let context = SentenceWords.context(for: word, in: text) ?? SentenceContext(sentence: text, target: word.range, complete: false)
        model.lookup(word.text, context: context)
    }

    /// The text as it reads, each word a link; the one picked in bold.
    private func attributed(_ words: [SentenceWords.Word]) -> AttributedString {
        let ns = text as NSString
        var result = AttributedString()
        var position = 0
        for (i, word) in words.enumerated() {
            result += AttributedString(ns.substring(with: NSRange(location: position, length: word.range.location - position)))
            var link = AttributedString(word.text)
            link.link = URL(string: "dictword://\(i)")
            if i == chosen {
                link.inlinePresentationIntent = .stronglyEmphasized
                link.underlineStyle = .single
            }
            result += link
            position = NSMaxRange(word.range)
        }
        result += AttributedString(ns.substring(from: position))
        return result
    }
}
