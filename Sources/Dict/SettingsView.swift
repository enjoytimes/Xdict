import AVFoundation
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The settings window's tabs, in toolbar order.
enum SettingsTab: CaseIterable {
    case general, explanation, dictionaries, speech

    var title: String {
        switch self {
        case .general: return "通用"
        case .explanation: return "释义"
        case .dictionaries: return "词典"
        case .speech: return "朗读"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .explanation: return "text.bubble"
        case .dictionaries: return "character.book.closed"
        case .speech: return "speaker.wave.2"
        }
    }

    @MainActor @ViewBuilder func view(engines: [Explainer.Engine]) -> some View {
        switch self {
        case .general: GeneralSettings()
        case .explanation: ExplanationSettings(order: Explainer.Order(engines))
        case .dictionaries: DictionarySettings()
        case .speech: SpeechSettings()
        }
    }
}

/// One tab's settings: a grouped form at the window's width. A row shown or hidden resizes the window at once: the
/// tabs alone would wait for the window's next event, the page meanwhile squeezed or adrift (a second click on it
/// landing somewhere else).
private struct SettingsPage<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        Form { content }
            .formStyle(.grouped)
            .frame(width: 480)
            .fixedSize()
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { _ in
                DispatchQueue.main.async { SettingsWindow.fitAll() }
            }
    }
}

/// A section's footnote, left-aligned however many lines it takes.
private struct Footnote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.caption).foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// How a lookup starts, what it does on its own, the history, the permissions, and the capture report.
private struct GeneralSettings: View {
    @AppStorage(AppDelegate.hoverDefaultsKey) private var hover = true
    @AppStorage("autoPlay", store: AppDefaults.store) private var autoPlay = false
    @State private var copied = false

    var body: some View {
        SettingsPage {
            Section("查词") {
                LabeledContent("查询选中文字", value: "⌥D")
                Toggle("按住 ⌥ 查询指针下的单词", isOn: $hover)
                    .onChange(of: hover) { SettingsWindow.shared.hoverChanged(hover) }
                Toggle("自动播放单词发音", isOn: $autoPlay)
            }
            LoginItemSection()
            HistorySection()
            PermissionsSection()
            Section {
                LabeledContent("取词诊断信息") {
                    Button(copied ? "已复制" : "复制") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(SettingsWindow.shared.diagnostics(), forType: .string)
                        copied = true
                    }
                }
            } header: {
                Text("排查问题")
            } footer: {
                Footnote("最近一次取词用了哪个应用、哪种方法，不含选中的文字。")
            }
        }
    }
}

/// Login Items can also be changed in System Settings, so macOS remains the source of truth.
private struct LoginItemSection: View {
    @StateObject private var loginItem = LoginItemController()

    var body: some View {
        Section("启动") {
            Toggle("登录时自动启动 Xdict", isOn: Binding(get: { loginItem.isEnabled }, set: { loginItem.setEnabled($0) }))
            if loginItem.state == .requiresApproval {
                Footnote("请在系统设置的登录项中允许 Xdict 自动启动。")
                Button("打开登录项设置…") { loginItem.openSystemSettings() }
                Button("取消自动启动申请") { loginItem.setEnabled(false) }
            } else if loginItem.state == .notFound || loginItem.state == .unknown {
                Footnote("无法读取登录项状态，请检查系统设置。")
                Button("打开登录项设置…") { loginItem.openSystemSettings() }
            }
            if let error = loginItem.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { loginItem.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginItem.refresh()
        }
    }
}

/// Whether Dict may read the selection (Accessibility) and the screen (Screen Recording), checked again each time
/// Dict comes back to the front, as after granting one in System Settings.
private struct PermissionsSection: View {
    @State private var accessibility = Selection.isTrusted
    @State private var screenRecording = ScreenText.isPermitted

    var body: some View {
        Section {
            row("辅助功能", detail: "读取选中的文字", granted: accessibility) {
                Selection.promptForAccessibility()
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            }
            row("屏幕录制", detail: "读取 Kindle 等图片里的文字", granted: screenRecording) {
                ScreenText.requestPermission()
                ScreenText.openSettings()
            }
        } header: {
            Text("权限")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            accessibility = Selection.isTrusted
            screenRecording = ScreenText.isPermitted
        }
    }

    private func row(_ title: String, detail: String, granted: Bool, open: @escaping () -> Void) -> some View {
        LabeledContent {
            if granted {
                Label("已允许", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Button("打开系统设置…", action: open)
            }
        } label: {
            Text(title)
            Text(detail)
        }
    }
}

/// The engines that write the Chinese explanation, tried in the order dragged here, each failure handing the lookup
/// to the next: − switches one off, + on again (tried last). Under each engine switched on, its model; the Anthropic
/// login while that engine is on.
private struct ExplanationSettings: View {
    @State var order: Explainer.Order
    @AppStorage("model", store: AppDefaults.store) private var localModel = LookupModel.defaultModel
    @AppStorage(ClaudeCode.modelKey, store: AppDefaults.store) private var claudeCodeModel = ClaudeCode.defaultModel
    @AppStorage(Codex.modelKey, store: AppDefaults.store) private var codexModel = ""
    @AppStorage(Codex.effortKey, store: AppDefaults.store) private var codexEffort = Codex.defaultEffort
    @AppStorage(FallbackReminders.neverKey, store: AppDefaults.store) private var neverRemindFallbacks = false
    @AppStorage(FallbackReminders.untilKey, store: AppDefaults.store) private var remindAfter = 0.0
    @AppStorage(WordContrast.defaultsKey, store: AppDefaults.store) private var showWordContrast = true
    @State private var localModels: [String]?
    /// The engine being dragged, while it is.
    @State private var dragging: Explainer.Engine?

    var body: some View {
        SettingsPage {
            Section {
                // Dragged by hand (a Form's rows don't take onMove on the Mac), the others making way as it passes
                // over them, as in a list.
                ForEach(order.enabled) { engine in
                    VStack(alignment: .leading, spacing: 8) {
                        EngineRow(engine: engine, enabled: true, detail: detail(engine), unavailable: unavailable(engine),
                                  canToggle: order.canDisable) { change { $0.disable(engine) } }
                        model(engine).padding(.leading, 28)
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                    .onDrag {
                        dragging = engine
                        return NSItemProvider(object: engine.rawValue as NSString)
                    } preview: {
                        Text(engine.title).padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                    }
                    .onDrop(of: [.text], delegate: ReorderDrop(target: engine, dragging: $dragging) { moved in
                        withAnimation(.snappy(duration: 0.25)) { change { $0.move(moved, onto: engine) } }
                    })
                }
            } header: {
                Text("生成中文释义，从上往下尝试")
            } footer: {
                Footnote("拖动调整先后：上面的没装好、没登录，或还没写出内容就出错，就用下一个。点 − 停用，点 + 启用。")
            }
            if !order.disabled.isEmpty {
                Section {
                    ForEach(order.disabled) { engine in
                        EngineRow(engine: engine, enabled: false, detail: detail(engine), unavailable: unavailable(engine),
                                  canToggle: true) { change { $0.enable(engine) } }
                    }
                } header: {
                    Text("未启用")
                }
            }
            // Its login matters only while that engine is on.
            if order.enabled.contains(.claudeAPI) { ClaudeSection() }
            Section {
                Toggle("显示同义词与反义词图示对比", isOn: $showWordContrast)
            } header: {
                Text("近反义词对比")
            } footer: {
                Footnote("在查词弹窗中提供「同义词与反义词对比」折叠区块，用简图辨析最常见的近义词和反义词。仅在展开且使用 ChatGPT（Codex）或 Claude 等云端模型时按需生成，关闭后不显示也不占用额度。")
            }
            Section {
                Toggle("不再显示模型不可用提醒", isOn: $neverRemindFallbacks)
                    .onChange(of: neverRemindFallbacks) { _, never in
                        if !never { remindAfter = 0 }
                    }
                if !neverRemindFallbacks, remindAfter > Date().timeIntervalSince1970 {
                    LabeledContent("模型不可用提醒", value: "今天已关闭")
                    Button("恢复提醒") { remindAfter = 0 }
                }
            } header: {
                Text("面板提醒")
            } footer: {
                Footnote("适用于所有释义模型的额度用尽、连接失败等切换提醒。关闭提醒后，仍会按顺序自动尝试下一个模型。")
            }
        }
        .task { localModels = await Ollama.models() }
    }

    private func change(_ edit: (inout Explainer.Order) -> Void) {
        edit(&order)
        Explainer.engines = order.enabled
    }

    private func detail(_ engine: Explainer.Engine) -> String {
        switch engine {
        case .claudeCode: return "思考强度 medium"
        case .codex: return "思考强度 \(codexEffort)，流式显示"
        case .claudeAPI: return "按 API 用量计费"
        default: return "在本机运行，不联网"
        }
    }

    /// Why it can't answer on this Mac, if it can't.
    private func unavailable(_ engine: Explainer.Engine) -> String? {
        switch engine {
        case .claudeCode: return ClaudeCode.executablePath == nil ? "没有找到 Claude Code（claude 命令）" : nil
        case .codex: return Codex.executablePath == nil ? "没有找到 Codex（codex 命令）" : nil
        case .claudeAPI: return Claude.isConfigured ? nil : "未登录"
        default: return localModels?.isEmpty == true ? "无法连接 Ollama（localhost:11434）" : nil
        }
    }

    /// The engine's model, chosen here; the Anthropic API's is fixed.
    @ViewBuilder private func model(_ engine: Explainer.Engine) -> some View {
        switch engine {
        case .claudeCode:
            Picker("模型", selection: $claudeCodeModel) {
                ForEach(ClaudeCode.models, id: \.id) { Text($0.name).tag($0.id) }
            }
        case .codex:
            let models = Codex.models
            let selected = Codex.model(selected: codexModel, among: models)
            Picker("模型", selection: Binding(get: { selected }, set: { codexModel = $0 })) {
                ForEach(models, id: \.id) { Text($0.name).tag($0.id) }
                if !models.contains(where: { $0.id == selected }) {
                    Text(Codex.name(for: selected)).tag(selected)
                }
            }
            Picker("思考强度", selection: $codexEffort) {
                Text("low（更快）").tag("low")
                Text("medium（更充分）").tag("medium")
            }
        case .claudeAPI:
            LabeledContent("模型", value: Claude.displayName)
        default:
            Picker("模型", selection: $localModel) {
                // The saved one stays listed while Ollama's list loads, or when Ollama is off.
                ForEach(Array(Set((localModels ?? []) + [localModel])).sorted(), id: \.self) { Text($0).tag($0) }
            }
            .disabled(localModels?.isEmpty != false)
        }
    }
}

/// A row of 设置 (an engine, a voice) as another is dragged over it: the dragged one takes its place at once, so the
/// rows move as the pointer does; the drop only ends the drag.
private struct ReorderDrop<Item: Equatable>: DropDelegate {
    let target: Item
    @Binding var dragging: Item?
    let move: (Item) -> Void

    func dropEntered(info: DropInfo) {
        guard let dragging, dragging != target else { return }
        move(dragging)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        dragging = nil
        return true
    }
}

/// One engine in 设置 › 释义: − or + on the left, its name and what it costs, why it can't answer here if it can't,
/// and on one switched on, the handle it is dragged by.
private struct EngineRow: View {
    let engine: Explainer.Engine
    let enabled: Bool
    let detail: String
    let unavailable: String?
    let canToggle: Bool
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: toggle) {
                Image(systemName: enabled ? "minus.circle.fill" : "plus.circle.fill")
                    .font(.title3)
                    .foregroundStyle(enabled ? (canToggle ? Color.red : Color.secondary) : Color.green)
            }
            .buttonStyle(.plain)
            .disabled(!canToggle)
            .help(enabled ? (canToggle ? "停用" : "至少要启用一个") : "启用，排在最后")
            .accessibilityLabel(enabled ? "停用 \(engine.title)" : "启用 \(engine.title)")
            VStack(alignment: .leading, spacing: 2) {
                Text(engine.title).foregroundStyle(enabled ? .primary : .secondary)
                if let unavailable {
                    Text(unavailable).font(.caption).foregroundStyle(.orange)
                } else {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if enabled {
                Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary).help("拖动调整先后")
            }
        }
    }
}

/// The Merriam-Webster keys and the bundled ECDICT.
private struct DictionarySettings: View {
    @ObservedObject private var apple = AppleReferenceManager.shared

    var body: some View {
        SettingsPage {
            Section {
                KeyField(title: "Collegiate Dictionary", key: .mwCollegiate, note: "发音和英文释义")
                KeyField(title: "Learner's Dictionary", key: .mwLearners, note: "IPA 音标和学习者释义，优先用于中文释义")
            } header: {
                Text("Merriam-Webster")
            } footer: {
                Link("在 dictionaryapi.com 免费申请 key", destination: URL(string: "https://dictionaryapi.com/register/index")!)
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                Picker("词形与词义参考", selection: Binding(get: { apple.requested }, set: { apple.select($0) })) {
                    ForEach(ReferenceSource.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                AppleReferenceStatus(manager: apple)
                LabeledContent("ECDICT") {
                    Text(ECDict.shared.isAvailable ? "已内置" : "未找到（运行 scripts/build-ecdict.py 后重新编译）")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("离线词典")
            } footer: {
                Footnote("用来判断一个词是不是单词、它是哪个词的变形、有哪些短语，以及没有 Merriam-Webster 释义时给模型的中文参考。"
                    + "ECDICT 还提供考试标签和词频星级，由 skywind3000 整理（MIT 许可；它汇集的部分早期资料未注明授权），Xdict 修正了部分释义并补充了新词。"
                    + "Apple 词典用「词典」App 里下载的牛津美式英语词典和牛津英汉汉英词典；不提供考试标签和词频星级；Xdict 自己补进 ECDICT 的新词（如 quiet quitting）Apple 词典没有时仍会用。"
                    + "首次使用要在后台建立索引（约十几秒），之后沿用；词典内容不会被复制，索引里只有词形和位置。")
            }
            .onAppear { apple.refresh() }
        }
    }
}

/// What 设置 › 词典 says about the Apple dictionaries: in force, being prepared, or why not.
private struct AppleReferenceStatus: View {
    @ObservedObject var manager: AppleReferenceManager

    var body: some View {
        switch manager.state {
        case .off:
            LabeledContent("当前使用") { Text(ReferenceSource.ecdict.displayName).foregroundStyle(.secondary) }
        case let .ready(detail):
            LabeledContent("当前使用") { Text(ReferenceSource.apple.displayName).foregroundStyle(.secondary) }
            Text(detail).font(.caption).foregroundStyle(.secondary)
        case let .building(fraction, note):
            LabeledContent("当前使用") { Text("\(ReferenceSource.ecdict.displayName)（Apple 词典准备中）").foregroundStyle(.secondary) }
            HStack {
                ProgressView(value: max(fraction, 0.02))
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
        case let .unavailable(reason), let .failed(reason):
            LabeledContent("当前使用") { Text("\(ReferenceSource.ecdict.displayName)（Apple 词典不可用）").foregroundStyle(.orange) }
            Text(reason).font(.caption).foregroundStyle(.orange)
            Button("重新检查") { manager.refresh() }
        }
    }
}

/// What 设置 › 朗读 says about each voice: whether it can read here, and what to do when it can't. A Mac without
/// Edge or Kokoro (as a friend's may be) still reads every sentence, in the system voice.
enum VoiceAvailability {
    struct Row: Equatable {
        let status: String
        let detail: String
        let usable: Bool
        /// Not here, and 设置 can download it.
        var installable = false
    }

    /// The settings probe's `--without-helpers`: the page as on a Mac with neither Edge nor Kokoro.
    nonisolated(unsafe) static var assumeNoHelpers = false

    static let betterVoiceHint = "可在 系统设置 › 辅助功能 › 朗读内容 › 系统声音 › 管理声音 里下载更自然的英文声音，如 Ava（高级）"

    static func edge(installed: Bool) -> Row {
        installed ? Row(status: "", detail: "在线朗读，句子会发给微软", usable: true)
            : Row(status: "未安装", detail: "安装 Microsoft Edge 后就能用", usable: false)
    }

    static func kokoro(installed: Bool, appleSilicon: Bool) -> Row {
        if installed { return Row(status: "已安装", detail: "本机生成，不联网", usable: true) }
        if !appleSilicon { return Row(status: "不支持", detail: "需要 Apple 芯片的 Mac", usable: false) }
        return Row(status: "未安装（可选）", detail: "本机生成，不联网；下载约 430 MB", usable: false, installable: true)
    }

    /// How far a Kokoro download has got: the step, and how much of a file being downloaded has arrived.
    static func installing(_ progress: KokoroInstaller.Progress) -> String {
        let steps = ["准备", "下载安装工具", "下载 Python 运行环境", "下载语音模型", "下载声音", "检查能否朗读"]
        let step = steps.indices.contains(progress.step) ? steps[progress.step] : steps[0]
        let percent = progress.fraction.map { String(format: " %d%%", Int($0 * 100)) } ?? ""
        return "第 \(max(progress.step, 1))/\(progress.steps) 步：\(step)\(percent)"
    }

    /// The voice the system reads in (the best English one installed), and a better one to download unless it is
    /// already enhanced or premium.
    static func system(name: String?, quality: SentenceSpeaker.Quality?) -> Row {
        guard var name, let quality else { return Row(status: "系统默认", detail: betterVoiceHint, usable: true) }
        // A downloaded voice is named with its quality already: "Ava (Premium)".
        if let open = name.range(of: " (", options: .backwards), name.hasSuffix(")") { name = String(name[..<open.lowerBound]) }
        switch quality {
        case .premium: return Row(status: "\(name)（高级）", detail: "", usable: true)
        case .enhanced: return Row(status: "\(name)（增强）", detail: "", usable: true)
        case .standard: return Row(status: "\(name)（标准）", detail: betterVoiceHint, usable: true)
        }
    }

    static var edgeHere: Row { edge(installed: !assumeNoHelpers && EdgeSpeech.application() != nil) }

    static var kokoroHere: Row {
        kokoro(installed: !assumeNoHelpers && KokoroSpeech.shared.isInstalled, appleSilicon: isAppleSilicon)
    }

    static var systemVoice: Row {
        let voice = SentenceSpeaker.bestVoiceIdentifier().flatMap(AVSpeechSynthesisVoice.init(identifier:))
        return system(name: voice?.name, quality: voice.flatMap { SentenceSpeaker.Quality(rawValue: $0.quality.rawValue) })
    }

    /// Asked of the hardware, so a Rosetta process still finds Apple silicon (Kokoro's runtime has no Intel build).
    static var isAppleSilicon: Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1
    }
}

/// The voices that read a sentence aloud (SentenceSpeaker), in the order they are tried, dragged here: Edge once
/// switched on, Kokoro once downloaded, the system voice always (none below it is ever reached). Edge and Kokoro
/// each offer their voices, a sample read as one is chosen; Kokoro is downloaded and deleted here.
private struct SpeechSettings: View {
    @AppStorage(EdgeSpeech.voiceKey, store: AppDefaults.store) private var edgeVoice = EdgeSpeech.defaultVoice
    @AppStorage(KokoroSpeech.voiceKey, store: AppDefaults.store) private var kokoroVoice = KokoroSpeech.defaultVoice
    @ObservedObject private var installer = KokoroInstaller.shared
    // Checked again each time Dict comes to the front, as after installing Edge or a voice, and when an install ends.
    @State private var edgeRow = VoiceAvailability.edgeHere
    @State private var kokoroRow = VoiceAvailability.kokoroHere
    @State private var systemRow = VoiceAvailability.systemVoice
    @State private var removing: Int64?
    @State private var order = SentenceSpeaker.order(in: AppDefaults.store)
    /// The voice being dragged, while it is.
    @State private var dragging: SentenceSpeaker.Provider?

    var body: some View {
        SettingsPage {
            // A group per voice, its own voices under it, in the order dragged here.
            ForEach(Array(order.enumerated()), id: \.element) { index, provider in
                Section {
                    Group { rows(provider) }
                        .onDrop(of: [.text], delegate: ReorderDrop(target: provider, dragging: $dragging) { moved in
                            withAnimation(.snappy(duration: 0.25)) {
                                order.move(moved, onto: provider)
                                AppDefaults.store.set(order.map(\.rawValue), forKey: SentenceSpeaker.orderKey)
                            }
                        })
                } header: {
                    if index == 0 { Text("朗读句子的声音，从上往下尝试") }
                } footer: {
                    if index == order.count - 1 {
                        Footnote("拖动每组第一行调整先后。用不了的自动跳过；系统声音总能朗读，排在它下面的不会用到。Edge 的声音由后台一个看不见的 Edge 朗读，不碰你自己的 Edge 窗口和资料，闲置 5 分钟退出。选一个声音会读一句示范。读速在句子旁喇叭的下拉菜单里调。Merriam-Webster 没有录音的单词，不论 Edge 排在哪里，都先由 Edge 朗读（单词会发给微软）。")
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .onChange(of: installer.state) { refresh() }
        .alert("删除 Kokoro？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { _ in
            Button("删除", role: .destructive) {
                installer.remove()
                // Deleting leaves the installer idle as it was: nothing above changes to say so.
                refresh()
            }
            Button("取消", role: .cancel) {}
        } message: { size in
            Text("会删除它的语音模型和运行环境，腾出 \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))。以后想用可以再下载。")
        }
    }

    /// The rows of one voice's group, the first dragged by its handle.
    @ViewBuilder private func rows(_ provider: SentenceSpeaker.Provider) -> some View {
        switch provider {
        case .edge:
            // Used wherever it stands in the order: no switch of its own.
            if edgeRow.usable {
                dragged(provider, LabeledContent {
                    handle(provider)
                } label: {
                    Text("Microsoft Edge")
                    Text(edgeRow.detail)
                })
                VoicePicker(voices: EdgeSpeech.voices, selection: $edgeVoice) { .live(EdgeSpeech.shared.live(voice: $0)) }
            } else {
                dragged(provider, LabeledContent {
                    HStack {
                        Link("下载 Microsoft Edge…", destination: URL(string: "https://www.microsoft.com/edge/download")!)
                        handle(provider)
                    }
                } label: {
                    Text("Microsoft Edge")
                    Text(edgeRow.detail)
                })
            }
        case .kokoro:
            dragged(provider, kokoro)
            if kokoroRow.usable {
                VoicePicker(voices: KokoroSpeech.voices, selection: $kokoroVoice) { .remote(KokoroSpeech.shared.remote(voice: $0)) }
            }
        case .system:
            dragged(provider, LabeledContent {
                HStack {
                    Text(systemRow.status).foregroundStyle(.secondary)
                    if !systemRow.detail.isEmpty {
                        Button("打开…") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.universalaccess?SpokenContent")!)
                        }
                    }
                    handle(provider)
                }
            } label: {
                Text("系统声音")
                Text(systemRow.detail.isEmpty ? "总是可用" : "总是可用。" + systemRow.detail)
            })
        }
    }

    /// Where a voice's group says it can be dragged.
    private func handle(_ provider: SentenceSpeaker.Provider) -> some View {
        Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary).padding(.leading, 6).help("拖动调整先后")
    }

    /// A group's first row, by which the whole group is dragged.
    private func dragged<Row: View>(_ provider: SentenceSpeaker.Provider, _ row: Row) -> some View {
        row
            .contentShape(Rectangle())
            .onDrag {
                dragging = provider
                return NSItemProvider(object: provider.rawValue as NSString)
            } preview: {
                Text(title(provider)).padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
            }
    }

    private func title(_ provider: SentenceSpeaker.Provider) -> String {
        switch provider {
        case .edge: return "Microsoft Edge"
        case .kokoro: return "Kokoro"
        case .system: return "系统声音"
        }
    }

    private func refresh() {
        edgeRow = VoiceAvailability.edgeHere
        kokoroRow = VoiceAvailability.kokoroHere
        systemRow = VoiceAvailability.systemVoice
    }

    /// Kokoro's row: 下载 when it isn't here, how the download is going (取消 stops it), 删除 once it is here or an
    /// install left part of it.
    @ViewBuilder private var kokoro: some View {
        let partial = !kokoroRow.usable && installer.hasFiles && !VoiceAvailability.assumeNoHelpers
        LabeledContent {
            HStack {
                switch installer.state {
                case let .installing(progress):
                    if let fraction = progress.fraction {
                        ProgressView(value: fraction).frame(width: 90)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Button("取消") { installer.cancel() }
                case .idle, .failed:
                    if kokoroRow.usable {
                        Text(kokoroRow.status).foregroundStyle(.secondary)
                    } else if kokoroRow.installable {
                        Button(installer.state == .idle ? "下载" : "重试") { installer.install() }
                    } else {
                        Text(kokoroRow.status).foregroundStyle(.secondary)
                    }
                    if kokoroRow.usable || partial {
                        Button("删除…") { removing = KokoroInstaller.size(of: KokoroSpeech.shared.directory) }
                    }
                }
                handle(.kokoro)
            }
        } label: {
            Text("Kokoro")
            switch installer.state {
            case let .installing(progress): Text(VoiceAvailability.installing(progress))
            case let .failed(reason): Text("没有装好：\(reason)").foregroundStyle(.red)
            case .idle: Text(kokoroRow.detail)
            }
        }
    }
}

/// A helper's voices: choosing one keeps it and reads a sample in it, ▶ reads the sample again (■ stops it). A voice
/// that can't read the sample says so.
private struct VoicePicker: View {
    let voices: [SentenceSpeaker.Choice]
    @Binding var selection: String
    let reader: (String) -> SentenceSpeaker.Reader
    @ObservedObject private var speaker = SentenceSpeaker.shared
    @State private var failed: String?

    private var chosen: SentenceSpeaker.Choice {
        voices.first { $0.id == selection } ?? voices[0]
    }

    var body: some View {
        let playing = speaker.speaking == chosen.sample
        LabeledContent {
            HStack {
                Picker("声音", selection: $selection) {
                    ForEach(voices) { Text("\($0.name)  \($0.sound)").tag($0.id) }
                }
                .labelsHidden()
                .fixedSize()
                Button {
                    if playing { speaker.stop() } else { play() }
                } label: {
                    if playing && speaker.loading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: playing ? "stop.circle" : "play.circle")
                    }
                }
                .buttonStyle(.borderless)
                .help(playing ? "停止" : "试听")
                .accessibilityLabel(playing ? "停止试听" : "试听 \(chosen.name)")
            }
        } label: {
            Text("声音")
            if failed == selection {
                Text("\(chosen.name) 没能读出示范，可能没联网，或这台 Mac 上没有这个声音").foregroundStyle(.orange)
            } else {
                Text("选一个就会读一句示范")
            }
        }
        .onChange(of: selection) {
            SentenceSpeaker.shared.resetFailures()
            play()
        }
    }

    private func play() {
        failed = nil
        let voice = selection
        speaker.preview(chosen.sample, with: reader(voice)) { failed = voice }
    }
}

/// How long 历史 keeps a word that isn't a favorite: the reader types the number of days. A smaller number that
/// would delete entries asks first.
private struct HistorySection: View {
    @StateObject private var editor = RetentionEditor(days: HistorySettings.retentionDays, store: .shared,
                                                      save: { HistorySettings.retentionDays = $0 })

    var body: some View {
        Section {
            LabeledContent("未收藏的词保留") {
                HStack {
                    TextField("天数", text: $editor.text)
                        .labelsHidden()
                        .frame(width: 56)
                        .multilineTextAlignment(.trailing)
                        .onSubmit(editor.submit)
                    Text("天")
                    Button("保存", action: editor.submit).disabled(editor.typed == nil || editor.typed == editor.savedDays)
                }
            }
            if editor.typed == nil {
                Text("请输入 1 到 \(HistorySettings.maximumRetentionDays) 之间的整数").font(.caption).foregroundStyle(.red)
            }
        } header: {
            Text("查词历史")
        } footer: {
            Footnote("从最后一次查询（或取消收藏）算起。收藏的词一直保留。")
        }
        .alert("删除超过 \(editor.pending?.days ?? 0) 天的记录？",
               isPresented: Binding(get: { editor.pending != nil }, set: { if !$0 { editor.pending = nil } }),
               presenting: editor.pending) { change in
            Button("删除 \(change.deleting) 条", role: .destructive) { editor.confirm(change) }
            Button("取消", role: .cancel) {}
        } message: { change in
            Text("改成 \(change.days) 天后，有 \(change.deleting) 条没有收藏的记录已经超过这个天数，会马上删除，无法恢复。")
        }
    }
}

/// Claude explains words through the Anthropic API, logged in with the Anthropic CLI on its own `dict` profile.
private struct ClaudeSection: View {
    @StateObject private var login = AuthLoginLifecycle()

    var body: some View {
        Section {
            LabeledContent {
                HStack {
                    if login.loggingIn {
                        ProgressView().controlSize(.small)
                        Button("取消") { login.cancel() }
                    } else {
                        Button(login.loggedIn ? "重新登录" : "登录") {
                            guard let ant = Claude.antPath else { return }
                            let process = Process()
                            process.executableURL = URL(fileURLWithPath: ant)
                            process.arguments = ["--profile", Claude.profile, "auth", "login"]
                            process.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin"]
                            login.start(process)
                        }
                        .disabled(Claude.antPath == nil)
                    }
                }
            } label: {
                Text(login.loggedIn ? "已登录" : "未登录")
                Text(login.loggedIn ? "ant profile: \(Claude.profile)" : "登录 platform.claude.com 的 API 账号")
            }
            if Claude.antPath == nil {
                Text("需要先安装 Anthropic CLI：brew install anthropics/tap/ant").font(.caption).foregroundStyle(.orange)
            }
            if let message = login.message { Text(message).font(.caption).foregroundStyle(.secondary) }
        } header: {
            Text("Anthropic API")
        } footer: {
            Footnote("API 账号按用量计费，与 Claude 订阅分开。")
        }
        .onDisappear { login.cancel() }
    }
}

/// Owns the browser login child even when SwiftUI recreates its section. Only the current child may finish a login.
@MainActor
final class AuthLoginLifecycle: ObservableObject {
    @Published private(set) var loggedIn: Bool
    @Published private(set) var loggingIn = false
    @Published private(set) var message: String?
    private(set) var process: Process?
    private let isConfigured: () -> Bool
    private let terminationGrace: TimeInterval

    init(terminationGrace: TimeInterval = 1, isConfigured: @escaping () -> Bool = { Claude.isConfigured }) {
        self.terminationGrace = terminationGrace
        self.isConfigured = isConfigured
        loggedIn = isConfigured()
    }

    func start(_ child: Process) {
        cancel()
        process = child
        loggingIn = true
        message = "已在浏览器中打开授权页面…"
        child.terminationHandler = { [weak self] finished in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.process === finished else { return }
                self.process = nil
                self.loggingIn = false
                self.loggedIn = self.isConfigured()
                self.message = finished.terminationStatus == 0 && self.loggedIn
                    ? "登录成功" : "登录没有完成（退出码 \(finished.terminationStatus)）"
            }
        }
        do {
            try child.run()
        } catch {
            child.terminationHandler = nil
            process = nil
            loggingIn = false
            message = error.localizedDescription
        }
    }

    func cancel() {
        guard let child = process else { return }
        // Invalidate first: a termination callback may already be queued on the main thread.
        process = nil
        loggingIn = false
        message = "已取消登录"
        Self.stop(child, grace: terminationGrace)
    }

    deinit {
        if let process { Self.stop(process, grace: terminationGrace) }
    }

    private nonisolated static func stop(_ child: Process, grace: TimeInterval) {
        child.terminationHandler = nil
        guard child.isRunning else { return }
        child.terminate()
        // Retain this exact Process until escalation, never a naked PID or the controller's replacement child.
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, grace)) {
            guard child.isRunning else { return }
            kill(child.processIdentifier, SIGKILL)
        }
    }
}

/// One Merriam-Webster key: saved (never shown again) with 更换 and 清除, or a field to paste one.
private struct KeyField: View {
    let title: String
    let key: KeyStore.Key
    let note: String
    @State private var draft = ""
    @State private var saved = false
    @State private var replacing = false
    /// Why the last 保存 or 清除 didn't take: the key file couldn't be read or written.
    @State private var failed: String?

    var body: some View {
        LabeledContent {
            HStack {
                if saved && !replacing {
                    Label("已保存", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Button("更换") { replacing = true }
                    Button("清除") {
                        guard KeyStore.set(nil, for: key) else {
                            failed = "没能清除：key 文件读写失败，原来的 key 仍在使用"
                            return
                        }
                        failed = nil
                        MerriamWebster.clearCache()
                        saved = false
                    }
                } else {
                    SecureField("key", text: $draft, prompt: Text("粘贴 key"))
                        .labelsHidden()
                        .frame(width: 170)
                        .onSubmit(save)
                    Button("保存", action: save).disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                    if replacing {
                        Button("取消") {
                            draft = ""
                            replacing = false
                        }
                    }
                }
            }
        } label: {
            Text(title)
            if let failed {
                Text(failed).foregroundStyle(.red)
            } else {
                Text(note)
            }
        }
        .onAppear { saved = KeyStore.get(key) != nil }
    }

    private func save() {
        guard !draft.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        // The draft stays for another try: the key shown as saved would otherwise be the old one, or none.
        guard KeyStore.set(draft, for: key) else {
            failed = "没能保存：key 文件读写失败"
            return
        }
        failed = nil
        MerriamWebster.clearCache()
        draft = ""
        replacing = false
        saved = KeyStore.get(key) != nil
    }
}

@MainActor
final class SettingsWindow {
    static let shared = SettingsWindow()
    /// Set by the app: 通用's hover switch turned on or off.
    var hoverChanged: (Bool) -> Void = { _ in }
    /// Set by the app: how the last capture went, for 复制取词诊断信息.
    var diagnostics: () -> String = { "还没有取过词" }
    private var window: NSWindow?

    func show() {
        if window == nil { window = Self.makeWindow(engines: Explainer.engines) }
        window?.center()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Sizes every settings window (the app's, a probe's) to its page showing.
    static func fitAll() {
        for window in NSApp.windows where window.contentViewController is NSTabViewController { fitToPage(window) }
    }

    /// Sizes `window` to its selected tab's page, the top edge where it was.
    static func fitToPage(_ window: NSWindow) {
        guard let tabs = window.contentViewController as? NSTabViewController,
              tabs.tabViewItems.indices.contains(tabs.selectedTabViewItemIndex),
              let page = tabs.tabViewItems[tabs.selectedTabViewItemIndex].viewController else { return }
        // What the page asks for: its view's own fitting size is the size it has been given.
        let change = page.preferredContentSize.height - window.contentLayoutRect.height
        guard abs(change) >= 1 else { return }
        var frame = window.frame
        frame.origin.y -= change
        frame.size.height += change
        window.setFrame(frame, display: true, animate: true)
    }

    /// One tab's page, as SettingsPage lays it out (tests build pages of their own with it).
    static func page<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        SettingsPage { content() }
    }

    /// The settings as Mac apps lay them out: a tab per topic in the toolbar, the window titled by the tab and
    /// sized to it, growing (top edge fixed) when a section appears in it.
    static func makeWindow(engines: [Explainer.Engine]) -> NSWindow {
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        for tab in SettingsTab.allCases {
            let page = NSHostingController(rootView: tab.view(engines: engines))
            page.sizingOptions = .preferredContentSize
            page.title = tab.title
            let item = NSTabViewItem(viewController: page)
            item.label = tab.title
            item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: tab.title)
            tabs.addTabViewItem(item)
        }
        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        return window
    }
}
