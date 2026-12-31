import SwiftUI

/// The engine and its key, the Merriam-Webster keys, how long 历史 keeps a word, and how to set up Back Tap.
struct SettingsScreen: View {
    @ObservedObject private var setupState = PhoneSetup.state
    @State private var engine = Explainer.engine
    @AppStorage(PhoneLookupPolicy.allowNetworkKey, store: AppDefaults.store) private var shortcutNetwork = false
    @AppStorage(PhoneLookupPolicy.recordHistoryKey, store: AppDefaults.store) private var shortcutHistory = false
    @StateObject private var retention = RetentionEditor(days: HistorySettings.retentionDays, store: .shared,
                                                         save: { HistorySettings.retentionDays = $0; PhoneSetup.settingsDidSave() })

    var body: some View {
        NavigationStack {
            Form {
                if let warning = setupState.warning {
                    Section { Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                }
                Section {
                    Picker("生成中文释义", selection: $engine) {
                        ForEach(Explainer.Engine.offered) { e in Text(e.title).tag(e) }
                    }
                    .onChange(of: engine) { _, value in Explainer.engine = value; PhoneSetup.settingsDidSave() }
                } header: {
                    Text("释义引擎")
                } footer: {
                    Text("用你自己的 API Key，按各家用量计费。所选引擎出错或没网时，改用 iPhone 上的 Apple 本机模型（需要开启 Apple 智能）。"
                         + (PhoneEngines.localModelAvailable ? "" : "本机模型目前不可用，没网时仍可查看本地词典释义。"))
                }
                ForEach(PhoneEngines.providers, id: \.engine) { provider in ProviderSection(provider: provider) }
                Section {
                    KeyField(title: "Collegiate Dictionary", key: .mwCollegiate)
                    KeyField(title: "Learner's Dictionary", key: .mwLearners)
                } header: {
                    Text("Merriam-Webster（读音、英文释义）")
                } footer: {
                    Link("在 dictionaryapi.com 免费申请 key", destination: URL(string: "https://dictionaryapi.com/register/index")!)
                }
                VoiceSection()
                Section {
                    Toggle("允许剪贴板及截屏快捷查询联网", isOn: $shortcutNetwork)
                        .onChange(of: shortcutNetwork) { PhoneSetup.settingsDidSave() }
                    Toggle("记录剪贴板及截屏快捷查询历史", isOn: $shortcutHistory)
                        .onChange(of: shortcutHistory) { PhoneSetup.settingsDidSave() }
                } header: {
                    Text("快捷指令与隐私")
                } footer: {
                    Text("截屏图像仅由 Dict 在设备上识别，Dict 不保存或上传图像。开启联网查询后，复制的文字及选中的识别句子可能发送给所选释义服务，查词及候选词可能发送给 Merriam-Webster。开启快捷查询历史后，符合历史记录条件的词和所在句子会保存在本机，收藏内容不受普通保留天数限制。关闭联网时仅使用本机词典及可用的 Apple 本机模型，不记录历史。「仅在本机查」也不记录历史。主 App 手动查询及主动共享不受这些开关影响。")
                }
                Section {
                    HStack {
                        Text("未收藏的词保留")
                        TextField("天数", text: $retention.text).keyboardType(.numberPad).multilineTextAlignment(.trailing).frame(width: 70)
                        Text("天")
                        Spacer()
                        Button("保存", action: retention.submit).disabled(retention.typed == nil || retention.typed == retention.savedDays)
                    }
                    if retention.typed == nil {
                        Text("请输入 1 到 \(HistorySettings.maximumRetentionDays) 之间的整数").font(.caption).foregroundStyle(.red)
                    }
                } header: {
                    Text("查词历史")
                } footer: {
                    Text("从最后一次查询（或取消收藏）算起。收藏的词一直保留。")
                }
                .alert("删除超过 \(retention.pending?.days ?? 0) 天的记录？",
                       isPresented: Binding(get: { retention.pending != nil }, set: { if !$0 { retention.pending = nil } }),
                       presenting: retention.pending) { change in
                    Button("删除 \(change.deleting) 条", role: .destructive) { retention.confirm(change) }
                    Button("取消", role: .cancel) {}
                } message: { change in
                    Text("改成 \(change.days) 天后，有 \(change.deleting) 条没有收藏的记录会马上删除，无法恢复。")
                }
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("第一步：新建快捷指令").font(.subheadline.weight(.semibold))
                        Text("""
                        1. 打开系统「快捷指令」App，点右上角「+」新建。
                        2. 搜索并添加「拍摄截屏」作为第 1 步。
                        3. 再搜索「Dict」，添加「Dict 查词（截屏）」作为第 2 步。
                        4. 确认第 2 步的「截屏」已接上第 1 步的「截屏」（没接上就点它手动选「截屏」），「文字」保持留空。
                        5. 点顶部改名为「截屏查词」，点右上角「完成」。
                        """)
                        .font(.callout)

                        Text("第二步：绑定到「轻点背面」").font(.subheadline.weight(.semibold))
                        Text("""
                        1. 打开系统「设置 → 辅助功能 → 触控 → 轻点背面」。
                        2. 点「轻点两下」（或「轻点三下」）。
                        3. 滑到最下方「快捷指令」分组，勾选「截屏查词」。
                        """)
                        .font(.callout)

                        Text("第三步：按需开启联网与历史").font(.subheadline.weight(.semibold))
                        Text("快捷查询默认仅在本机查词且不记录历史。如需调用云端模型或记入历史，请在上方「快捷指令与隐私」里分别打开对应开关。")
                            .font(.callout)

                        Text("使用方法").font(.subheadline.weight(.semibold))
                        Text("""
                        在「图书」或 Kindle 里看书时：长按选中单词 → 点「拷贝」→ 轻点两下手机背面。
                        Dict 会识别当前页面中这个词所在的完整句子，并在顶部浮窗显示「本句中的意思」（一页出现多句时会让你选一句）。
                        """)
                        .font(.callout)

                        Text("提示：系统可能询问是否允许本次粘贴；疑似敏感内容仍需单独确认。Dict 不控制「快捷指令」自身是否保留截屏。拷贝整句时会直接翻译整句；想点句中的词，可在 Dict 主界面粘贴该句。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("在图书 / Kindle 里查词（轻点背面）")
                }
                Section {
                    Text("在 Safari、备忘录等 App 里选中文字 → 共享 → 往下拉到「拷贝」下方 → 点「Dict 查词」（第一次没看到时，滑到最底部点「编辑操作…」打开它）。\n提示：Apple「图书」的共享面板不展示第三方操作扩展，建议直接用上面的「轻点背面」截屏查词。")
                        .font(.callout)
                } header: {
                    Text("在其他 App 里查词")
                }
                Section {
                    Text("ECDICT 由 skywind3000 整理（MIT 许可；它汇集的部分早期资料未注明授权），用于考试标签、词频星级和词形；Dict 修正了其中部分释义并补充了新词。")
                        .font(.footnote).foregroundStyle(.secondary)
                } header: {
                    Text("离线词典")
                }
            }
            .navigationTitle("设置")
        }
    }
}

/// The voice that reads a sentence aloud: the best English voice the iPhone has (SentenceSpeaker).
private struct VoiceSection: View {
    var body: some View {
        Section("朗读句子") {
            Text("用 iPhone 的系统声音朗读。在「设置 → 辅助功能 → 朗读内容 → 声音 → 英语」下载 Premium 声音（如 Ava）会更自然，Dict 会自动选用。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

/// A provider's key, and the model to use from those the key can reach.
private struct ProviderSection: View {
    let provider: PhoneEngines.Provider
    /// Changes when the key is saved or cleared, so the model list is asked for again.
    @State private var keyVersion = 0

    var body: some View {
        Section(provider.engine.title) {
            KeyField(title: "API Key", key: provider.key, onChange: { keyVersion += 1 })
            ModelField(provider: provider, keyVersion: keyVersion)
        }
    }
}

/// An API key: entered, never shown back; stored in the Keychain the extension shares.
private struct KeyField: View {
    let title: String
    let key: KeyStore.Key
    var onChange: () -> Void = {}
    @State private var draft = ""
    @State private var saved = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                SecureField(saved ? "\(title)（已保存，粘贴新 key 替换）" : title, text: $draft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit(save)
                if !draft.isEmpty { Button("保存", action: save).buttonStyle(.borderless) }
                if saved && draft.isEmpty {
                    Button("清除", role: .destructive) { store(nil) }.buttonStyle(.borderless)
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        }
        .onAppear {
            saved = KeyStore.get(key) != nil
            error = PhoneSetup.keyReadWarning()
        }
    }

    private func save() { store(draft) }

    /// Shown as saved or cleared only once the Keychain took it; otherwise the typed key stays, with the reason.
    private func store(_ value: String?) {
        guard KeyStore.set(value, for: key) else {
            error = value == nil ? "没能清除，请再试一次。" : "没能保存到钥匙串，请再试一次。"
            return
        }
        error = nil
        if key == .mwCollegiate || key == .mwLearners { MerriamWebster.clearCache() }
        draft = ""
        saved = KeyStore.get(key) != nil
        onChange()
    }
}

/// The model to use: picked from the models the saved key can use, asked of the provider; typed when the list
/// can't be had (no key yet, no network). Empty means the default.
private struct ModelField: View {
    let provider: PhoneEngines.Provider
    let keyVersion: Int
    @State private var name = ""
    @State private var models: [String] = []
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        Group {
            if models.isEmpty {
                HStack {
                    Text("模型").foregroundStyle(.secondary)
                    TextField(provider.defaultModel, text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .multilineTextAlignment(.trailing)
                    if loading { ProgressView() }
                }
            } else {
                Picker("模型", selection: $name) {
                    Text("默认（\(provider.defaultModel)）").tag("")
                    ForEach(choices, id: \.self) { Text($0).tag($0) }
                }
            }
            if let error {
                HStack {
                    Text("没能取得模型列表：\(error)").font(.caption).foregroundStyle(.red)
                    Spacer()
                    Button("重试") { Task { await load() } }.font(.caption).buttonStyle(.borderless)
                }
            }
        }
        .onChange(of: name) { _, value in PhoneEngines.setModel(value, for: provider) }
        .onAppear { name = AppDefaults.store.string(forKey: "model.\(provider.engine.rawValue)") ?? "" }
        .task(id: keyVersion) { await load() }
    }

    /// The provider's models, and the one already chosen even if the list no longer has it.
    private var choices: [String] {
        let listed = models.filter { $0 != provider.defaultModel || name == $0 }
        return name.isEmpty || listed.contains(name) ? listed : [name] + listed
    }

    private func load() async {
        guard PhoneSetup.refreshSharedSettings().trusted, KeyStore.get(provider.key) != nil else {
            models = []
            error = nil
            return
        }
        loading = true
        defer { loading = false }
        do {
            models = try await PhoneEngines.models(provider)
            error = models.isEmpty ? "列表里没有可用的对话模型" : nil
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }
}
