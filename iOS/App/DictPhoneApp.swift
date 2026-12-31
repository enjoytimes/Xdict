import SwiftUI

@main
struct DictPhoneApp: App {
    @Environment(\.scenePhase) private var phase

    init() {
        MainActor.assumeIsolated { _ = PhoneSetup.refreshSharedSettings() }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                // The extension and the Shortcuts action write 历史 while the app is away: read it again on return.
                .onChange(of: phase) { _, now in
                    if now == .active {
                        _ = PhoneSetup.refreshSharedSettings()
                        HistoryStore.shared.reload()
                        HistoryStore.shared.purgeNow()
                    }
                }
        }
    }
}

struct RootView: View {
    enum Tab: Hashable { case lookup, history, favorites, settings }
    @State private var tab = Tab.lookup

    var body: some View {
        TabView(selection: $tab) {
            SearchScreen(openSettings: { tab = .settings })
                .tabItem { Label("查词", systemImage: "magnifyingglass") }.tag(Tab.lookup)
            HistoryScreen(favoritesOnly: false)
                .tabItem { Label("历史", systemImage: "clock") }.tag(Tab.history)
            HistoryScreen(favoritesOnly: true)
                .tabItem { Label("收藏", systemImage: "star") }.tag(Tab.favorites)
            SettingsScreen()
                .tabItem { Label("设置", systemImage: "gearshape") }.tag(Tab.settings)
        }
    }
}

/// Type or paste a word, phrase or sentence; the card fills in below.
struct SearchScreen: View {
    let openSettings: () -> Void
    @ObservedObject private var setupState = PhoneSetup.state
    @StateObject private var model: LookupModel = {
        let model = LookupModel()
        model.history = .shared
        return model
    }()
    @State private var text = ""
    /// The sentence whose words can be tapped, once one is looked up.
    @State private var sentence: String?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let warning = setupState.warning {
                        Label(warning, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                    }
                    HStack {
                        TextField("输入单词或句子", text: $text)
                            .textFieldStyle(.roundedBorder)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.search)
                            .focused($focused)
                            .onSubmit { look(up: text) }
                        // A system paste button reads the clipboard without asking each time.
                        PasteButton(payloadType: String.self) { strings in
                            guard let pasted = strings.first else { return }
                            Task { @MainActor in
                                // Kindle adds the book's citation to what it copies.
                                let copied = SelectedTerm.withoutCitation(pasted, from: "com.amazon.Lassen")
                                text = copied
                                look(up: copied)
                            }
                        }
                        .labelStyle(.iconOnly)
                    }
                    if let sentence { SentencePicker(text: sentence, model: model) }
                    if model.mwState != .idle || model.translating || !model.translation.isEmpty || model.missingMWKey || model.showsLocalReference || model.translationError != nil {
                        CardView(model: model, openSettings: openSettings)
                    } else if sentence == nil {
                        Text("输入或粘贴英文单词、短语或句子。查句子时，点句中的词可以看它在本句中的意思。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                .padding()
            }
            // The keyboard goes as soon as the page is scrolled or 完成 is tapped, uncovering the tabs below.
            .scrollDismissesKeyboard(.immediately)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") { focused = false }
                }
            }
            .navigationTitle("Dict")
        }
    }

    private func look(up raw: String) {
        focused = false
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        sentence = SentenceWords.offersWords(trimmed) ? trimmed : nil
        let settings = PhoneSetup.refreshSharedSettings()
        let options = settings.options(for: .explicitText)
        model.history = options.recordsHistory ? .shared : nil
        model.services = PhoneLookupServices.make(options: options, engines: settings.engines, settings: settings)
        model.lookup(trimmed)
    }
}
