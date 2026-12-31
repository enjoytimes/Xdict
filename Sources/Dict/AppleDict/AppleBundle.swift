import CryptoKit
import Foundation

/// An Apple dictionary bundle (`*.dictionary`) found on this Mac, identified by its CFBundleIdentifier.
/// Apple downloads them as assets under /System/Library/AssetsV2; they need not be enabled in Dictionary.app.
struct AppleBundle: Equatable {
    static let noadIdentifier = "com.apple.dictionary.NOAD"
    static let ocdIdentifier = "com.apple.dictionary.zh_CN-en.OCD"

    let identifier: String
    let url: URL
    /// The names of Info.plist's variable key fields, in order (NOAD has five, OCD six).
    let keyFields: [String]
    let version: String

    var bodyURL: URL { url.appendingPathComponent("Contents/Resources/Body.data") }
    var keyTextURL: URL { url.appendingPathComponent("Contents/Resources/KeyText.data") }

    static let assetRoots = ["/System/Library/AssetsV2/com_apple_MobileAsset_DictionaryServices_dictionary3macOS"]

    /// Reads `url`'s Info.plist; nil when it isn't a bundle with the key layout this reader knows.
    init?(url: URL) {
        guard let data = try? Data(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let identifier = plist["CFBundleIdentifier"] as? String,
              let indexes = plist["IDXDictionaryIndexes"] as? [[String: Any]],
              let fields = (indexes.first?["IDXIndexDataFields"] as? [String: Any])?["IDXVariableDataFields"] as? [[String: Any]],
              (indexes.first?["IDXIndexBigEndian"] as? Bool) == false
        else { return nil }
        let names = fields.compactMap { $0["IDXDataFieldName"] as? String }
        guard names.count == fields.count, names.count >= 4, names[0] == "DCSKeyword", names[1] == "DCSHeadword",
              names[2] == "DCSEntryTitle", names[3] == "DCSAnchor"
        else { return nil }
        self.identifier = identifier
        self.url = url
        self.keyFields = names
        self.version = plist["CFBundleShortVersionString"] as? String ?? ""
    }

    /// Each bundle under `roots` whose identifier is in `identifiers`. When one identifier is found twice (an asset
    /// being replaced), the one with the higher `_ContentVersion` wins, then the later path: never the download time.
    static func locate(_ identifiers: Set<String>, roots: [String] = assetRoots) -> [String: AppleBundle] {
        var best: [String: (bundle: AppleBundle, content: Int)] = [:]
        let fm = FileManager.default
        for root in roots {
            guard let assets = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for asset in assets.sorted() where asset.hasSuffix(".asset") {
                let assetURL = URL(fileURLWithPath: root).appendingPathComponent(asset)
                let content = Self.contentVersion(assetURL.appendingPathComponent("Info.plist"))
                let dataURL = assetURL.appendingPathComponent("AssetData")
                for name in ((try? fm.contentsOfDirectory(atPath: dataURL.path)) ?? []).sorted() where name.hasSuffix(".dictionary") {
                    guard let bundle = AppleBundle(url: dataURL.appendingPathComponent(name)), identifiers.contains(bundle.identifier)
                    else { continue }
                    if let old = best[bundle.identifier], old.content > content { continue }
                    best[bundle.identifier] = (bundle, content)
                }
            }
        }
        return best.mapValues(\.bundle)
    }

    private static func contentVersion(_ plist: URL) -> Int {
        guard let data = try? Data(contentsOf: plist),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let properties = dict["MobileAssetProperties"] as? [String: Any]
        else { return 0 }
        return (properties["_ContentVersion"] as? Int) ?? Int((properties["_ContentVersion"] as? String) ?? "") ?? 0
    }

    /// Identifies this exact content: any change to the files the index is built from changes it.
    func fingerprint() -> String {
        var parts = [identifier, version, keyFields.joined(separator: ","), "\(AppleIndex.formatVersion)"]
        for url in [bodyURL, keyTextURL, url.appendingPathComponent("Contents/Info.plist")] {
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? -1
            let time = (attributes?[.modificationDate] as? Date).map { Int($0.timeIntervalSince1970 * 1_000_000) } ?? -1
            parts.append("\(size):\(time):\(Self.edgeDigest(url))")
        }
        return parts.joined(separator: "|")
    }

    /// A digest of the first and last 64 KB of a file: a replacement of the same size and time still shows in one of them.
    private static func edgeDigest(_ url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "-" }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 65_536)) ?? Data()
        let end = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: end > 65_536 ? end - 65_536 : 0)
        let tail = (try? handle.read(upToCount: 65_536)) ?? Data()
        return SHA256.hash(data: head + tail).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}
