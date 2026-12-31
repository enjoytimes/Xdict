import Combine
import Foundation

struct PhoneSetupStatus {
    let runtime: PhoneRuntime
    let historyURL: URL?
    let hasSharedDefaults: Bool
    let hasDictionary: Bool
    let warning: String?
}

/// One operation's preferences. Never re-read a provider model while its answer is streaming.
struct PhoneSettingsSnapshot {
    let engine: Explainer.Engine
    let models: [Explainer.Engine: String]
    let retentionDays: Int
    let shortcutNetwork: Bool
    let shortcutHistory: Bool
    let trusted: Bool
    let warning: String?

    var engines: [Explainer.Engine] { Explainer.chain(engine) }

    func options(for source: PhoneLookupSource) -> PhoneLookupOptions {
        guard trusted else { return .localOnly }
        guard source.isShortcutClipboard else {
            return .init(allowsNetwork: true, recordsHistory: true, allowsLocalModel: true)
        }
        guard shortcutNetwork else { return .localOnly }
        return .init(allowsNetwork: true, recordsHistory: shortcutHistory, allowsLocalModel: true)
    }
}

@MainActor
final class PhoneSetupState: ObservableObject {
    @Published fileprivate(set) var warning: String?
}

/// Startup paths are fixed once, before any dictionary/history singleton is opened. Settings are not cached here.
enum PhoneSetup {
    static var appGroup: String { Bundle.main.object(forInfoDictionaryKey: "DictAppGroup") as? String ?? "" }
    static let runtime = PhoneRuntime(bundleURL: Bundle.main.bundleURL)
    @MainActor static let state = PhoneSetupState()
    @MainActor private static var status: PhoneSetupStatus?

    static var appBundleURL: URL {
        let main = Bundle.main.bundleURL
        return runtime == .actionExtension ? main.deletingLastPathComponent().deletingLastPathComponent() : main
    }

    @MainActor
    @discardableResult
    static func run() -> PhoneSetupStatus {
        if let status { return status }
        let group = appGroup
        let validGroup = !group.isEmpty && !group.contains("$(")
        let container = validGroup ? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) : nil
        let defaults = container.flatMap { _ in UserDefaults(suiteName: group) }
        AppDefaults.store = defaults ?? .standard
        ECDictSQLite.resourceProfile = runtime == .actionExtension ? .constrained : .standard
        let dictionaryURL = appBundleURL.appendingPathComponent("ecdict.sqlite")
        let hasDictionary = FileManager.default.isReadableFile(atPath: dictionaryURL.path)
        ECDict.databaseURL = hasDictionary ? dictionaryURL : nil
        let historyURL: URL?
        var warnings: [String] = []
        if let container {
            let sharedHistory = container.appendingPathComponent("history.sqlite")
            historyURL = sharedHistory
            HistoryStore.defaultURL = sharedHistory
        } else if runtime == .application {
            // Explicit app-only fallback. Extensions and Intents must never write to this path.
            historyURL = HistoryStore.defaultURL
        } else {
            historyURL = nil
        }
        if defaults == nil {
            warnings.append(runtime == .application
                ? "共享配置不可用：主 App 的本机数据无法与共享面板或快捷指令共享。快捷查询仅本机、不记录历史，请检查 Dict 的 App Group 配置。"
                : "共享配置不可用：本次仅查本地词典，不联网、不保存历史或收藏。请先打开 Dict 检查共享配置。")
        }
        if !hasDictionary { warnings.append("本地词典文件不可用，请重新安装 Dict。") }
        let result = PhoneSetupStatus(runtime: runtime, historyURL: historyURL,
                                      hasSharedDefaults: defaults != nil, hasDictionary: hasDictionary,
                                      warning: warnings.isEmpty ? nil : warnings.joined(separator: "\n"))
        status = result
        state.warning = result.warning
        return result
    }

    /// Read the verified App Group suite at an operation boundary, not on streaming chunks. When the App Group
    /// container/suite itself is unavailable, requests fail closed. `cfprefsd` serves `UserDefaults(suiteName:)`
    /// live across processes; `CFPreferencesAppSynchronize` returns false for App Group domains on iOS.
    @MainActor
    static func refreshSharedSettings() -> PhoneSettingsSnapshot {
        let status = run()
        let trusted = status.hasSharedDefaults
        let warning = status.warning
        state.warning = warning
        return PhoneSettingsSnapshot(engine: Explainer.engine,
            models: Dictionary(uniqueKeysWithValues: PhoneEngines.providers.map { ($0.engine, PhoneEngines.model($0)) }),
            retentionDays: HistorySettings.retentionDays,
            shortcutNetwork: trusted && AppDefaults.store.bool(forKey: PhoneLookupPolicy.allowNetworkKey),
            shortcutHistory: trusted && AppDefaults.store.bool(forKey: PhoneLookupPolicy.recordHistoryKey),
            trusted: trusted, warning: warning)
    }

    @MainActor
    static func keyReadWarning() -> String? {
        let engine = Explainer.engine
        let keys: [KeyStore.Key] = [.mwCollegiate, .mwLearners] + (PhoneEngines.provider(engine).map { [$0.key] } ?? [])
        let results = keys.map { KeyStore.read($0) }
        if results.contains(.interactionNotAllowed) {
            return KeyStore.unlockHint
        }
        if results.contains(.unavailable) { return "钥匙串暂不可用，请稍后重试；本地词典仍可使用。" }
        if results.contains(.invalidData) { return "钥匙串中的配置无法解析，未覆盖已有数据。请打开 Dict 检查配置。" }
        return nil
    }

    /// Called after a save, so a failed persistence boundary is visible rather than silently acknowledged.
    @MainActor
    static func settingsDidSave() {
        _ = refreshSharedSettings()
    }
}
