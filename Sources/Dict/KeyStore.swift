import Foundation
import Security

/// API keys. On the Mac they live in `~/Library/Application Support/Dict/keys.json`, readable only by the user
/// (0600): the app is signed with a self-signed certificate that has no team ID, so macOS ties Keychain access to
/// the exact binary and asks again after every rebuild. On iPhone they are one Keychain item in an access group the
/// app and its extension share (`DictKeychainGroup` in their Info.plist).
enum KeyStore {
    enum Key: String, CaseIterable {
        case mwCollegiate = "mw.collegiate"
        case mwLearners = "mw.learners"
        // The iPhone app's engines, each billed by its provider.
        case anthropic = "api.anthropic"
        case openAI = "api.openai"
        case xAI = "api.xai"
        case deepSeek = "api.deepseek"
    }

    enum KeyReadResult: Equatable {
        case value(String)
        case missing
        case interactionNotAllowed
        case unavailable
        case invalidData

        /// Shared by the app, cards and Intent snippets; only an access restriction suggests unlocking.
        var userHint: String? {
            switch self {
            case .value, .missing: return nil
            case .interactionNotAllowed: return KeyStore.unlockHint
            case .unavailable: return "钥匙串暂不可用，请稍后再试。"
            case .invalidData: return "API key 配置损坏，无法读取。"
            }
        }
    }

    static let unlockHint = "钥匙串暂时无法访问。若设备刚刚重启，请先解锁一次再查词。"

    static let fileURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Dict/keys.json")

    private static let lock = NSLock()

    /// Compatibility for callers that need only the configured value.
    static func get(_ key: Key, at url: URL = fileURL) -> String? {
        guard case let .value(value) = read(key, at: url) else { return nil }
        return value
    }

    /// `url` is the Mac's file, which tests replace with their own; the iPhone's Keychain item doesn't use it.
    static func read(_ key: Key, at url: URL = fileURL) -> KeyReadResult {
        lock.lock()
        defer { lock.unlock() }
        #if os(iOS)
        let item = readKeychainItem()
        return keychainReadResult(key, status: item.status, data: item.data)
        #else
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return .missing }
        catch { return .unavailable }
        return readValue(key, data: data)
        #endif
    }

    /// Pure mapping, also testable on macOS without accessing or changing a real Keychain item.
    static func keychainReadResult(_ key: Key, status: OSStatus, data: Data?) -> KeyReadResult {
        switch status {
        case errSecItemNotFound: return .missing
        case errSecInteractionNotAllowed: return .interactionNotAllowed
        case errSecSuccess:
            guard let data else { return .invalidData }
            return readValue(key, data: data)
        default: return .unavailable
        }
    }

    private static func readValue(_ key: Key, data: Data) -> KeyReadResult {
        guard let keys = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return .invalidData }
        guard let value = keys[key.rawValue], !value.isEmpty else { return .missing }
        return .value(value)
    }

    /// Saves the trimmed value; an empty value deletes the key. Returns false if the file couldn't be written, or
    /// couldn't be read (writing then would lose every other key in it). A file that reads but holds no keys (cut
    /// short) is moved aside as it is, so saving works again and nothing in it is lost.
    @discardableResult
    static func set(_ value: String?, for key: Key, at url: URL = fileURL) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var keys = load(url) ?? setAside(url) else { return false }
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        keys[key.rawValue] = trimmed.isEmpty ? nil : trimmed
        return save(keys, to: url)
    }

    #if os(iOS)
    private static let keychainItem: [String: Any] = {
        var item: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "Dict",
                                   kSecAttrAccount as String: "keys"]
        if let group = Bundle.main.object(forInfoDictionaryKey: "DictKeychainGroup") as? String { item[kSecAttrAccessGroup as String] = group }
        return item
    }()

    private static func readKeychainItem() -> (status: OSStatus, data: Data?) {
        var query = keychainItem
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result as? Data)
    }

    /// Nil for unreadable or corrupt data: set/migration must never overwrite that item.
    private static func load(_ url: URL = fileURL) -> [String: String]? {
        let item = readKeychainItem()
        if item.status == errSecItemNotFound { return [:] }
        guard item.status == errSecSuccess, let data = item.data else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: String]
    }

    /// Callers hold `lock`.
    private static func save(_ keys: [String: String], to url: URL = fileURL) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: keys, options: [.sortedKeys]) else { return false }
        // Readable by the extension once the phone has been unlocked after a restart; never copied to a backup or
        // another device.
        let attributes: [String: Any] = [kSecValueData as String: data,
                                         kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let update = SecItemUpdate(keychainItem as CFDictionary, attributes as CFDictionary)
        if update == errSecSuccess { return true }
        guard update == errSecItemNotFound else { return false }
        return SecItemAdd(keychainItem.merging(attributes) { $1 } as CFDictionary, nil) == errSecSuccess
    }

    /// An item that can't be read now (before the first unlock) may be fine later: never replaced.
    private static func setAside(_ url: URL) -> [String: String]? { nil }
    #else
    /// No file yet is no keys; nil when the file is there but can't be read as keys.
    private static func load(_ url: URL = fileURL) -> [String: String]? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return [:]
        } catch {
            return nil
        }
        return try? JSONSerialization.jsonObject(with: data) as? [String: String]
    }

    /// A file that reads but isn't keys goes to `keys.json.damaged-<time>` beside it, its permissions kept, and the
    /// keys start again empty. One that can't be read at all (no permission) may be fine: nil, and it stays.
    private static func setAside(_ url: URL) -> [String: String]? {
        guard (try? Data(contentsOf: url)) != nil else { return nil }
        let aside = url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent).damaged-\(Int(Date().timeIntervalSince1970))")
        return rename(url.path, aside.path) == 0 ? [:] : nil
    }

    /// Writes a 0600 temporary file next to the destination and renames it over, so the keys are never
    /// readable by others and a failed write never leaves a truncated file. Callers hold `lock`.
    private static func save(_ keys: [String: String], to url: URL = fileURL) -> Bool {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let data = try JSONSerialization.data(withJSONObject: keys, options: [.prettyPrinted, .sortedKeys])
            let temp = dir.appendingPathComponent(".keys-\(UUID().uuidString).json")
            guard fm.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
            guard rename(temp.path, url.path) == 0 else {
                try? fm.removeItem(at: temp)
                return false
            }
            return true
        } catch {
            return false
        }
    }
    #endif

    // MARK: - Migration

    private static let keychainService = "io.github.enjoytimes.dict"

    /// Moves keys from earlier storage (the Keychain, with one macOS prompt per key, once; UserDefaults)
    /// and drops keys of services the app no longer uses (Oxford).
    static func migrate() {
        let known = Set(Key.allCases.map(\.rawValue))
        lock.lock()
        if let stored = load(), stored.keys.contains(where: { !known.contains($0) }) {
            _ = save(stored.filter { known.contains($0.key) })
        }
        lock.unlock()
        // Old copies are removed only after the key is safely in the file.
        let legacyDefaultsKey = "mwAPIKey"
        if let value = UserDefaults.standard.string(forKey: legacyDefaultsKey) {
            if get(.mwCollegiate) != nil || set(value, for: .mwCollegiate) {
                UserDefaults.standard.removeObject(forKey: legacyDefaultsKey)
            }
        }
        for key in Key.allCases {
            let item: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: keychainService,
                kSecAttrAccount as String: key.rawValue,
            ]
            // Check existence without reading the secret, so keys that were never stored don't prompt.
            guard SecItemCopyMatching(item as CFDictionary, nil) == errSecSuccess else { continue }
            if get(key) == nil {
                var query = item
                query[kSecReturnData as String] = true
                var result: CFTypeRef?
                guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
                      let data = result as? Data, let value = String(data: data, encoding: .utf8) else { continue }
                _ = set(value, for: key)
            }
            if get(key) != nil { SecItemDelete(item as CFDictionary) }
        }
    }
}
