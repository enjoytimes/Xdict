import Foundation
import Testing
@testable import Dict

/// Drives `AppleReferenceManager` on synthetic bundles, with its own defaults, cache folder and "process-wide provider"
/// so the real selection is untouched.
@MainActor private final class ManagerRig {
    let folder: URL
    let cache: URL
    let manager: AppleReferenceManager
    var installed: ReferenceProvider = ECDictProvider()
    var bundles: [String: AppleBundle] = [:]
    var builds = 0
    /// Held by a build until the test lets it go, to observe the "building" state and to race a second request.
    var gate: DispatchSemaphore?

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("dict-manager-\(UUID().uuidString)", isDirectory: true)
        cache = folder.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let defaults = UserDefaults(suiteName: "dict-manager-\(UUID().uuidString)")!
        manager = AppleReferenceManager(defaults: defaults)
        manager.cacheDirectory = cache
        manager.locate = { [unowned self] in bundles }
        manager.install = { [unowned self] in installed = $0 }
        manager.build = { [unowned self] noad, ocd, url, cancelled, progress in
            let gate = MainActor.assumeIsolatedIfPossible { self.gate }
            gate?.wait()
            DispatchQueue.main.async { self.builds += 1 }
            return try AppleIndexBuilder.build(noad: noad, ocd: ocd, destination: url,
                                               expecting: .init(articles: 1, forms: 1, word: nil), isCancelled: cancelled, progress: progress)
        }
    }

    func installDictionaries(ocd: Bool = true) throws {
        bundles[AppleBundle.noadIdentifier] = try SyntheticNOAD.write(to: folder)
        bundles[AppleBundle.ocdIdentifier] = ocd ? try SyntheticOCD.write(to: folder) : nil
    }

    func wait(_ what: String = "state", timeout: TimeInterval = 20, until condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return true
    }

    var indexFiles: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: cache.path)) ?? []).filter { $0.hasPrefix("apple-ref-") && $0.hasSuffix(".sqlite") }
    }
}

private extension MainActor {
    /// Reads main-actor state from the build's background thread without hopping: the tests set it before any build starts.
    static func assumeIsolatedIfPossible<T>(_ body: @MainActor () -> T) -> T {
        if Thread.isMainThread { return MainActor.assumeIsolated(body) }
        return DispatchQueue.main.sync { MainActor.assumeIsolated(body) }
    }
}

@MainActor @Suite(.serialized) struct AppleReferenceManagerTests {
    @Test func ecdictIsTheDefaultAndNothingIsBuilt() throws {
        let rig = try ManagerRig()
        #expect(rig.manager.requested == .ecdict)
        rig.manager.refresh()
        #expect(rig.manager.state == .off && rig.manager.effective == .ecdict)
        #expect(rig.installed.source == .ecdict)
        #expect(rig.builds == 0)
    }

    @Test func missingDictionariesFallBackToECDICTAndSayWhatToDo() throws {
        let rig = try ManagerRig()
        rig.manager.select(.apple)
        guard case let .unavailable(reason) = rig.manager.state else { Issue.record("state \(rig.manager.state)"); return }
        #expect(reason.contains("词典"))
        #expect(rig.manager.requested == .apple, "the request is kept, so installing the dictionary later is enough")
        #expect(rig.manager.effective == .ecdict && rig.installed.source == .ecdict)
    }

    @Test func theFirstSelectionBuildsInTheBackgroundThenSwitches() async throws {
        let rig = try ManagerRig()
        try rig.installDictionaries()
        rig.manager.select(.apple)
        guard case .building = rig.manager.state else { Issue.record("state \(rig.manager.state)"); return }
        #expect(rig.installed.source == .ecdict, "ECDICT stays in force while the index is built")
        #expect(await rig.wait { rig.manager.effective == .apple })
        guard case let .ready(detail) = rig.manager.state else { Issue.record("state \(rig.manager.state)"); return }
        #expect(detail.contains("9.9") && detail.contains("8.8"))
        #expect(rig.installed.source == .apple)
        #expect(rig.installed.isWord("allowing") && !rig.installed.isWord("zzyzx"))
        #expect(rig.indexFiles.count == 1 && rig.builds == 1)
    }

    @Test func aBuiltIndexIsReusedWithoutBuildingAgain() async throws {
        let rig = try ManagerRig()
        try rig.installDictionaries()
        rig.manager.select(.apple)
        #expect(await rig.wait { rig.manager.effective == .apple })
        rig.manager.refresh()
        #expect(rig.manager.effective == .apple, "ready at once: nothing to build")
        guard case .ready = rig.manager.state else { Issue.record("state \(rig.manager.state)"); return }
        #expect(rig.builds == 1)
    }

    @Test func aDamagedIndexIsBuiltAgain() async throws {
        let rig = try ManagerRig()
        try rig.installDictionaries()
        rig.manager.select(.apple)
        #expect(await rig.wait { rig.manager.effective == .apple })
        let file = rig.cache.appendingPathComponent(rig.indexFiles[0])
        try Data("not a database".utf8).write(to: file)
        // The next time the source is chosen (a relaunch does the same): the file on disk is what is checked.
        rig.manager.select(.ecdict)
        rig.manager.select(.apple)
        #expect(rig.installed.source == .ecdict, "a broken index is never put in force")
        #expect(await rig.wait { rig.manager.effective == .apple })
        #expect(rig.builds == 2)
    }

    @Test func aReplacedDictionaryGetsANewIndexAndTheOldOneGoes() async throws {
        let rig = try ManagerRig()
        try rig.installDictionaries()
        rig.manager.select(.apple)
        #expect(await rig.wait { rig.manager.effective == .apple })
        let first = rig.indexFiles
        // Apple ships a new NOAD: other bytes, same identifier.
        let replacement = SyntheticDictionary(identifier: AppleBundle.noadIdentifier, version: "10.0", entries: SyntheticNOAD.entries,
                                              keys: SyntheticNOAD.keys)
        rig.bundles[AppleBundle.noadIdentifier] = try replacement.write(to: rig.folder, name: "NOAD2.dictionary")
        rig.manager.refresh()
        #expect(await rig.wait { if case .ready(let d) = rig.manager.state { return d.contains("10.0") } else { return false } })
        #expect(rig.builds == 2)
        #expect(rig.indexFiles.count == 1 && rig.indexFiles != first, "the index of the replaced dictionary is removed")
    }

    @Test func switchingBackToECDICTWhileBuildingDiscardsTheBuild() async throws {
        let rig = try ManagerRig()
        try rig.installDictionaries()
        let gate = DispatchSemaphore(value: 0)
        rig.gate = gate
        rig.manager.select(.apple)
        guard case .building = rig.manager.state else { Issue.record("state \(rig.manager.state)"); return }
        rig.manager.select(.ecdict)
        gate.signal()
        try await Task.sleep(nanoseconds: 700_000_000)
        #expect(rig.manager.state == .off && rig.manager.effective == .ecdict && rig.installed.source == .ecdict)
    }

    @Test func aBuildThatFinishesAfterTheUserSwitchedAwayIsNotInstalled() async throws {
        let rig = try ManagerRig()
        try rig.installDictionaries()
        let gate = DispatchSemaphore(value: 0)
        rig.gate = gate
        // A build past the point where it checks for cancellation: it finishes, successfully, for a request that is gone.
        rig.manager.build = { noad, ocd, url, _, progress in
            gate.wait()
            return try AppleIndexBuilder.build(noad: noad, ocd: ocd, destination: url,
                                               expecting: .init(articles: 1, forms: 1, word: nil), isCancelled: { false }, progress: progress)
        }
        rig.manager.select(.apple)
        rig.manager.select(.ecdict)
        gate.signal()
        #expect(await rig.wait("index written") { !rig.indexFiles.isEmpty })
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(rig.manager.state == .off && rig.manager.effective == .ecdict && rig.installed.source == .ecdict)
    }

    @Test func aRequestMadeAgainWhileBuildingDoesNotInstallAStaleResult() async throws {
        let rig = try ManagerRig()
        try rig.installDictionaries()
        let gate = DispatchSemaphore(value: 0)
        rig.gate = gate
        rig.manager.select(.apple)
        // The user switches away and back: the first build's completion belongs to a superseded request.
        rig.manager.select(.ecdict)
        rig.manager.select(.apple)
        gate.signal()
        gate.signal()
        #expect(await rig.wait { rig.manager.effective == .apple })
        #expect(rig.indexFiles.count == 1)
    }

    @Test func aBuildThatFailsFallsBackAndSaysWhy() async throws {
        let rig = try ManagerRig()
        try rig.installDictionaries()
        rig.manager.build = { _, _, _, _, _ in throw AppleDictError.malformed("boom") }
        rig.manager.select(.apple)
        #expect(await rig.wait { if case .failed = rig.manager.state { return true } else { return false } })
        guard case let .failed(reason) = rig.manager.state else { return }
        #expect(reason.contains("boom"))
        #expect(rig.installed.source == .ecdict && rig.manager.effective == .ecdict)
        #expect(rig.indexFiles.isEmpty, "nothing half-built is left in place")
    }

    @Test func aDictionaryChangedDuringTheBuildIsNotPublished() async throws {
        let rig = try ManagerRig()
        try rig.installDictionaries()
        let noad = rig.bundles[AppleBundle.noadIdentifier]!
        let inner = rig.manager.build
        rig.manager.build = { a, b, c, d, e in
            let stats = try inner(a, b, c, d, e)
            // Apple rewrites the file after it was read.
            try Data("changed".utf8).write(to: noad.keyTextURL)
            return stats
        }
        rig.manager.select(.apple)
        #expect(await rig.wait { if case .failed = rig.manager.state { return true } else { return false } })
        #expect(rig.indexFiles.isEmpty && rig.installed.source == .ecdict)
    }

    @Test func withoutTheChineseDictionaryAppleStillWorksButHasNoGlosses() async throws {
        let rig = try ManagerRig()
        try rig.installDictionaries(ocd: false)
        rig.manager.select(.apple)
        #expect(await rig.wait { rig.manager.effective == .apple })
        guard case let .ready(detail) = rig.manager.state else { Issue.record("state \(rig.manager.state)"); return }
        #expect(detail.contains("没有牛津英汉汉英"))
        #expect(rig.installed.resolve("allowing").entry?.translations == [])
        #expect(rig.installed.isWord("allowing"))
    }

    @Test func theChoiceIsRememberedAcrossLaunches() throws {
        let suite = "dict-manager-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let first = AppleReferenceManager(defaults: defaults)
        first.install = { _ in }
        first.locate = { [:] }
        first.select(.apple)
        #expect(AppleReferenceManager(defaults: defaults).requested == .apple)
        first.select(.ecdict)
        #expect(AppleReferenceManager(defaults: defaults).requested == .ecdict)
    }

    @Test func twoProcessesDoNotBuildAtOnce() async throws {
        // The lock a second Dict would wait on: while it is held, a publish waits and then finds the finished file.
        let rig = try ManagerRig()
        try rig.installDictionaries()
        let noad = rig.bundles[AppleBundle.noadIdentifier]!, ocd = rig.bundles[AppleBundle.ocdIdentifier]
        let target = rig.cache.appendingPathComponent(AppleIndex.fileName(noad: noad, ocd: ocd))
        try FileManager.default.createDirectory(at: rig.cache, withIntermediateDirectories: true)
        let fd = open(rig.cache.appendingPathComponent("build.lock").path, O_CREAT | O_RDWR, 0o644)
        #expect(flock(fd, LOCK_EX) == 0)
        let counter = Counter()
        let cache = rig.cache
        // On a thread of its own, as the manager does: it blocks while the lock is held.
        let done = Task { () -> Void in
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global().async {
                    continuation.resume(with: Result {
                        try AppleReferenceManager.publish(noad: noad, ocd: ocd, target: target, cache: cache, build: { a, b, c, _, _ in
                            counter.add()
                            return try AppleIndexBuilder.build(noad: a, ocd: b, destination: c, expecting: .init(articles: 1, forms: 1, word: nil))
                        }, isCancelled: { false }, progress: { _, _ in })
                    })
                }
            }
        }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        #expect(counter.value == 0, "it waits while another process holds the lock")
        flock(fd, LOCK_UN)
        close(fd)
        try await done.value
        #expect(counter.value == 1 && FileManager.default.fileExists(atPath: target.path))
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    func add() { lock.lock(); n += 1; lock.unlock() }
}

@MainActor @Suite(.serialized) struct AppleManagerFailureTests {
    @Test func aDictionaryThatBreaksAfterTheIndexWasBuiltRetiresTheSource() async throws {
        let rig = try ManagerRig()
        var ocdEntries = SyntheticOCD.entries
        ocdEntries[0].inner = "<span class=\"unclosed\">"
        rig.bundles[AppleBundle.noadIdentifier] = try SyntheticNOAD.write(to: rig.folder)
        rig.bundles[AppleBundle.ocdIdentifier] = try SyntheticDictionary(identifier: AppleBundle.ocdIdentifier, fieldCount: 6, entries: ocdEntries,
                                                                         keys: SyntheticOCD.keys).write(to: rig.folder, name: "OCD.dictionary")
        rig.manager.select(.apple)
        #expect(await rig.wait { rig.manager.effective == .apple })
        // The first Chinese lookup finds the damage: Settings says so and ECDICT takes over.
        _ = rig.installed.resolve("allow")
        #expect(await rig.wait { rig.manager.effective == .ecdict })
        guard case let .failed(reason) = rig.manager.state else { Issue.record("state \(rig.manager.state)"); return }
        #expect(reason.contains("ECDICT"))
        #expect(rig.installed.source == .ecdict)
    }
}
