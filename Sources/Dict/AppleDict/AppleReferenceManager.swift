import Foundation

/// Owns the "词典数据源" setting for Apple's dictionaries: finds the bundles, builds the lexical index in the background
/// the first time (and whenever Apple replaces a dictionary), and puts the provider in force once it is ready. Until then,
/// and whenever anything is missing or broken, ECDICT stays in force and the reason is shown in Settings.
@MainActor
final class AppleReferenceManager: ObservableObject {
    static let shared = AppleReferenceManager()
    static let defaultsKey = "referenceSource"

    enum State: Equatable {
        /// ECDICT was asked for.
        case off
        /// Apple was asked for but can't be used; `reason` says what to do.
        case unavailable(String)
        case building(fraction: Double, note: String)
        case ready(detail: String)
        case failed(String)
    }

    @Published private(set) var requested: ReferenceSource
    @Published private(set) var state: State = .off
    /// The source in force right now (ECDICT while Apple is still building).
    @Published private(set) var effective: ReferenceSource = .ecdict

    /// Where the bundles are and where the index is kept; tests point both at fixtures.
    var locate: () -> [String: AppleBundle] = { AppleBundle.locate([AppleBundle.noadIdentifier, AppleBundle.ocdIdentifier]) }
    var cacheDirectory: URL = AppleIndex.cacheDirectory
    var build: (AppleBundle, AppleBundle?, URL, @escaping @Sendable () -> Bool, @escaping @Sendable (Double, String) -> Void) throws -> AppleIndexBuilder.Stats =
        { try AppleIndexBuilder.build(noad: $0, ocd: $1, destination: $2, isCancelled: $3, progress: $4) }
    /// Put the provider in force; tests keep the process-wide selection out of it.
    var install: (ReferenceProvider) -> Void = { Reference.selected = $0 }

    private var generation = 0
    private var activeIndex: String?
    private var activeReference: AppleReference?
    private var buildTask: Task<Void, Never>?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = AppDefaults.store) {
        self.defaults = defaults
        requested = ReferenceSource(rawValue: defaults.string(forKey: Self.defaultsKey) ?? "") ?? .ecdict
    }

    func select(_ source: ReferenceSource) {
        guard source != requested else { return }
        requested = source
        defaults.set(source.rawValue, forKey: Self.defaultsKey)
        refresh()
    }

    /// The command-line probes: the source for this run only, without changing the setting.
    func useForThisRun(_ source: ReferenceSource) {
        requested = source
        refresh()
    }

    /// Re-reads the setting and the dictionaries on this Mac. Cheap when the index is already built.
    func refresh() {
        // Opening Settings asks again; a build under way is not started over.
        if requested == .apple, case .building = state { return }
        generation += 1
        let mine = generation
        buildTask?.cancel()
        buildTask = nil
        guard requested == .apple else {
            install(ECDictProvider())
            effective = .ecdict
            activeIndex = nil
            activeReference = nil
            state = .off
            return
        }
        let bundles = locate()
        guard let noad = bundles[AppleBundle.noadIdentifier] else {
            fallBack(.unavailable("未找到「牛津美式英语词典」。请打开「词典」App › 设置，勾选并下载它。"))
            return
        }
        let ocd = bundles[AppleBundle.ocdIdentifier]
        let target = cacheDirectory.appendingPathComponent(AppleIndex.fileName(noad: noad, ocd: ocd))

        // Already in force, built from exactly these files: nothing to do.
        if effective == .apple, activeIndex == target.lastPathComponent, case .ready = state { return }
        if FileManager.default.fileExists(atPath: target.path) {
            switch Self.load(target, noad: noad, ocd: ocd) {
            case let .success(reference):
                activate(reference, ocd: ocd, index: target)
                return
            case .failure:
                try? FileManager.default.removeItem(at: target)
            }
        }
        fallBack(.building(fraction: 0, note: "准备建立索引"))
        let cache = cacheDirectory
        let build = self.build
        let box = WeakManager(self)
        buildTask = Task {
            // A build is ten seconds of blocking work (and may wait on a lock): on a thread of its own, not one of the
            // few the concurrency runtime has for everything else.
            let cancelled = CancelFlag()
            let outcome: Result<Void, Error> = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .utility).async {
                        continuation.resume(returning: Result {
                            try Self.publish(noad: noad, ocd: ocd, target: target, cache: cache, build: build,
                                             isCancelled: { cancelled.isSet }) { fraction, note in
                                Task { @MainActor in box.manager?.report(mine, fraction, note) }
                            }
                        })
                    }
                }
            } onCancel: { cancelled.set() }
            await MainActor.run {
                guard let manager = box.manager, mine == manager.generation else { return }
                switch outcome {
                case .success:
                    switch Self.load(target, noad: noad, ocd: ocd) {
                    case let .success(reference): manager.activate(reference, ocd: ocd, index: target)
                    case let .failure(error): manager.fallBack(.failed("索引建好了却打不开：\(error)"))
                    }
                case let .failure(error):
                    if error is CancellationError { return }
                    manager.fallBack(.failed("建立索引失败：\(error)"))
                }
            }
        }
    }

    private func report(_ mine: Int, _ fraction: Double, _ note: String) {
        guard mine == generation, case .building = state else { return }
        state = .building(fraction: fraction, note: note)
    }

    private func fallBack(_ state: State) {
        install(ECDictProvider())
        effective = .ecdict
        activeIndex = nil
        activeReference = nil
        self.state = state
    }

    private func activate(_ reference: AppleReference, ocd: AppleBundle?, index: URL) {
        activeReference = reference
        reference.onFailure = { [weak self, weak reference] reason in
            Task { @MainActor in
                // Only the source in force can retire itself: a failure of a replaced generation is nobody's news.
                guard let self, let reference, self.activeReference === reference else { return }
                self.fallBack(.failed("读取 Apple 词典时出错，已改用 ECDICT：\(reason)"))
            }
        }
        install(reference)
        effective = .apple
        activeIndex = index.lastPathComponent
        let lexicon = reference.lexicon
        var detail = "NOAD \(lexicon.noad.version)"
        detail += ocd.map { " + 牛津英汉汉英 \($0.version)" } ?? "（没有牛津英汉汉英，无中文释义参考）"
        state = .ready(detail: detail + "，\(lexicon.count("form")) 个词形")
    }

    static func load(_ url: URL, noad: AppleBundle, ocd: AppleBundle?) -> Result<AppleReference, Error> {
        Result {
            let lexicon = try AppleLexicon(url: url, noad: noad, ocd: ocd)
            // The index must have been built from exactly these bundles (the file name already says so; this says it too).
            guard lexicon.meta("noad") == noad.fingerprint(), lexicon.meta("ocd") == (ocd?.fingerprint() ?? "") else {
                throw AppleDictError.malformed("index belongs to other dictionary files")
            }
            return try AppleReference(lexicon: lexicon)
        }
    }

    /// Builds into a private temporary file, checks the dictionaries did not change meanwhile, and renames it into place.
    /// One process builds at a time: a second waits on the lock, then finds the finished file.
    nonisolated static func publish(noad: AppleBundle, ocd: AppleBundle?, target: URL, cache: URL,
                                    build: (AppleBundle, AppleBundle?, URL, @escaping @Sendable () -> Bool, @escaping @Sendable (Double, String) -> Void) throws -> AppleIndexBuilder.Stats,
                                    isCancelled: @escaping @Sendable () -> Bool, progress: @escaping @Sendable (Double, String) -> Void) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        let lockFD = open(cache.appendingPathComponent("build.lock").path, O_CREAT | O_RDWR, 0o644)
        guard lockFD >= 0 else { throw AppleDictError.malformed("cannot take the build lock") }
        defer { close(lockFD) }
        while flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
            // Only "someone else holds it" is waited out; any other error would be waited on forever.
            guard errno == EWOULDBLOCK || errno == EINTR else { throw AppleDictError.malformed("cannot lock the index folder (errno \(errno))") }
            if isCancelled() { throw CancellationError() }
            progress(0, "另一个 Xdict 正在建立索引")
            Thread.sleep(forTimeInterval: 1)
        }
        defer { flock(lockFD, LOCK_UN) }
        if fm.fileExists(atPath: target.path) { return }

        // Whatever an interrupted build left behind: nobody else builds while this process holds the lock.
        for name in (try? fm.contentsOfDirectory(atPath: cache.path)) ?? [] where name.contains(".tmp-") {
            try? fm.removeItem(at: cache.appendingPathComponent(name))
        }
        let temp = cache.appendingPathComponent(target.lastPathComponent + ".tmp-\(getpid())")
        defer { try? fm.removeItem(at: temp) }
        let before = noad.fingerprint() + (ocd?.fingerprint() ?? "")
        _ = try build(noad, ocd, temp, isCancelled, progress)
        guard noad.fingerprint() + (ocd?.fingerprint() ?? "") == before else {
            throw AppleDictError.malformed("the dictionary files changed while the index was being built")
        }
        try fm.moveItem(at: temp, to: target)
        // Older generations are of dictionaries that are gone or replaced.
        for name in (try? fm.contentsOfDirectory(atPath: cache.path)) ?? []
        where name.hasPrefix("apple-ref-") && name.hasSuffix(".sqlite") && name != target.lastPathComponent {
            try? fm.removeItem(at: cache.appendingPathComponent(name))
        }
    }
}

/// Set when the task that started a build is cancelled; the build, on its own thread, polls it.
private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

/// A background build's way back to the manager that started it, without keeping that manager alive.
private final class WeakManager: @unchecked Sendable {
    weak var manager: AppleReferenceManager?
    init(_ manager: AppleReferenceManager) { self.manager = manager }
}
