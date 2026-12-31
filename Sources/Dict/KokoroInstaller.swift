import Foundation

/// Kokoro put on this Mac and taken off again from 设置 › 朗读, with nothing typed in Terminal: 下载 runs
/// install-kokoro.sh (carried in Dict's Resources) into KokoroSpeech's folder and shows how far it has got, 取消 stops
/// it with whatever it was running, 删除 removes the folder.
@MainActor
final class KokoroInstaller: ObservableObject {
    static let shared = KokoroInstaller(kokoro: .shared, script: Bundle.main.url(forResource: "install-kokoro", withExtension: "sh"))

    /// Where an install has got to: its step (of `steps`), and while a file downloads, the part of it that has arrived.
    struct Progress: Equatable {
        var step = 0
        var steps = 5
        var fraction: Double?
    }

    enum State: Equatable {
        case idle
        case installing(Progress)
        case failed(String)
    }

    /// What the script says as it goes.
    enum Line: Equatable {
        case step(Int, of: Int)
        /// A file is downloading to `path`, `size` bytes in all.
        case download(path: String, size: Int)
    }

    @Published private(set) var state: State = .idle
    let kokoro: KokoroSpeech
    let script: URL?
    private var pid: pid_t?
    private var cancelled = false
    /// The script's last words on its error output: why it stopped.
    private var lastError: String?
    /// The error output has been read to its end.
    private var errorsEnded = false
    private var download: (path: String, size: Int)?
    private var watch: Task<Void, Never>?
    private var outputTask: Task<Void, Never>?
    private var errorTask: Task<Void, Never>?
    private var killTask: Task<Void, Never>?

    init(kokoro: KokoroSpeech, script: URL?) {
        self.kokoro = kokoro
        self.script = script
    }

    var isInstalled: Bool { kokoro.isInstalled }

    /// The folder is there, installed or left by an install that stopped part way.
    var hasFiles: Bool { FileManager.default.fileExists(atPath: kokoro.directory.path) }

    nonisolated static func parse(_ line: String) -> Line? {
        let words = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        if words.count >= 2, words[0] == "step" {
            let numbers = words[1].trimmingCharacters(in: CharacterSet(charactersIn: ":")).split(separator: "/")
            guard numbers.count == 2, let step = Int(numbers[0]), let steps = Int(numbers[1]) else { return nil }
            return .step(step, of: steps)
        }
        if words.count == 3, words[0] == "download", let size = Int(words[1]), size > 0, !words[2].isEmpty {
            return .download(path: String(words[2]), size: size)
        }
        return nil
    }

    func install() {
        guard pid == nil else { return }
        guard let script else {
            state = .failed("Xdict 里没有安装脚本")
            return
        }
        var environment = ProcessInfo.processInfo.environment
        environment["KOKORO_DIR"] = kokoro.directory.path
        // The script's own folders for Python and uv's downloads, inside Kokoro's: a reader's uv settings would put
        // them elsewhere, out of 删除's reach, and Kokoro would break with a Python removed there.
        environment["UV_PYTHON_INSTALL_DIR"] = nil
        environment["UV_CACHE_DIR"] = nil

        cancelled = false
        lastError = nil
        errorsEnded = false
        download = nil
        state = .installing(Progress())

        let spawned: (pid: pid_t, stdout: FileHandle, stderr: FileHandle)
        do {
            spawned = try Self.spawnScript(script.path, environment: environment)
        } catch {
            state = .failed(error.localizedDescription)
            return
        }
        let childPID = spawned.pid
        self.pid = childPID
        DispatchQueue.global().async { [weak self] in
            var rawStatus: Int32 = 0
            while waitpid(childPID, &rawStatus, 0) == -1, errno == EINTR {}
            let exitStatus: Int32 = (rawStatus & 0x7f) == 0 ? ((rawStatus >> 8) & 0xff) : (128 + (rawStatus & 0x7f))
            Task { @MainActor in await self?.ended(childPID, status: exitStatus) }
        }
        outputTask = Task { [weak self] in
            for await line in ClaudeCode.lines(of: spawned.stdout) {
                guard let self, self.pid == childPID, let said = Self.parse(line) else { continue }
                self.heard(said)
            }
        }
        errorTask = Task { [weak self] in
            for await line in ClaudeCode.lines(of: spawned.stderr) {
                let line = line.trimmingCharacters(in: .whitespaces)
                guard let self, self.pid == childPID, !line.isEmpty else { continue }
                self.lastError = line.hasPrefix("error: ") ? String(line.dropFirst(7)) : line
            }
            if let self, self.pid == childPID { self.errorsEnded = true }
        }
        watch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                self?.measure()
            }
        }
    }

    /// Spawns `/bin/zsh <script>` in its own process group (`pgid == pid`) so `cancel()` can terminate the script
    /// and every child it launched (`curl`, `uv`, `python`) together without leaving orphans.
    private nonisolated static func spawnScript(_ path: String, environment: [String: String]) throws -> (pid: pid_t, stdout: FileHandle, stderr: FileHandle) {
        var outPipe: [Int32] = [0, 0], errPipe: [Int32] = [0, 0]
        guard pipe(&outPipe) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EMFILE) }
        guard pipe(&errPipe) == 0 else {
            close(outPipe[0]); close(outPipe[1])
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EMFILE)
        }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errPipe[1], 2)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attributes, 0)

        let argv = ["/bin/zsh", path].map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { envp.forEach { free($0) } }

        var childPID: pid_t = 0
        let status = posix_spawn(&childPID, "/bin/zsh", &actions, &attributes, argv, envp)
        close(outPipe[1])
        close(errPipe[1])
        guard status == 0 else {
            close(outPipe[0]); close(errPipe[0])
            throw POSIXError(POSIXErrorCode(rawValue: status) ?? .EIO)
        }
        return (childPID,
                FileHandle(fileDescriptor: outPipe[0], closeOnDealloc: true),
                FileHandle(fileDescriptor: errPipe[0], closeOnDealloc: true))
    }

    /// Stops the install and every child in its process group (`curl`, `uv`, `python`), escalating to `SIGKILL`
    /// if anything in the group ignores `SIGTERM`.
    func cancel() {
        guard let pid else { return }
        cancelled = true
        _ = kill(-pid, SIGTERM)
        killTask?.cancel()
        killTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, self?.pid == pid else { return }
            _ = kill(-pid, SIGKILL)
        }
    }

    /// Synchronous bounded termination for `applicationWillTerminate`: sends `SIGTERM` to the process group,
    /// waits briefly for it to exit, and escalates to `SIGKILL` before Dict terminates.
    func terminateOnExit() {
        guard let pid else { return }
        cancelled = true
        _ = kill(-pid, SIGTERM)
        for _ in 0..<12 where kill(-pid, 0) == 0 { usleep(25_000) }
        if kill(-pid, 0) == 0 {
            _ = kill(-pid, SIGKILL)
            for _ in 0..<4 where kill(-pid, 0) == 0 { usleep(25_000) }
        }
    }

    /// Takes Kokoro off this Mac: its server stopped, its folder gone.
    func remove() {
        guard pid == nil else { return }
        kokoro.shutdown()
        do {
            try FileManager.default.removeItem(at: kokoro.directory)
            state = .idle
        } catch {
            state = .failed("删除没有完成：\(error.localizedDescription)")
        }
    }

    /// The folder's size on disk, for 删除 to say what it frees.
    nonisolated static func size(of folder: URL) -> Int64 {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in files {
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return total
    }

    private func heard(_ line: Line) {
        guard case var .installing(progress) = state else { return }
        switch line {
        case let .step(step, steps):
            progress.step = step
            progress.steps = steps
            progress.fraction = nil
            download = nil
        case let .download(path, size):
            download = (path, size)
            progress.fraction = 0
        }
        state = .installing(progress)
    }

    private func measure() {
        guard case var .installing(progress) = state, let download,
              let bytes = (try? FileManager.default.attributesOfItem(atPath: download.path))?[.size] as? Int else { return }
        progress.fraction = min(Double(bytes) / Double(download.size), 1)
        if progress != state.progress { state = .installing(progress) }
    }

    private func ended(_ endedPID: pid_t, status: Int32) async {
        guard pid == endedPID else { return }
        if !cancelled {
            // Why it stopped, said last, can still be on its way from the error output once the script has gone: waited
            // for, about a second at most (something the script started may hold the pipe open). Counted in looks rather
            // than by the clock, so a main thread held up meanwhile still gets to read what arrived.
            for _ in 0..<50 where !errorsEnded && !cancelled { try? await Task.sleep(nanoseconds: 20_000_000) }
        }
        if cancelled {
            // The shell may exit on SIGTERM while a descendant ignores it: wait up to 1.5s for the process group
            // to empty, then escalate to SIGKILL before clearing `pid` and reporting idle.
            for _ in 0..<30 where kill(-endedPID, 0) == 0 {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if kill(-endedPID, 0) == 0 {
                _ = kill(-endedPID, SIGKILL)
                for _ in 0..<10 where kill(-endedPID, 0) == 0 {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
            }
        }
        guard pid == endedPID else { return }
        pid = nil
        watch?.cancel()
        watch = nil
        outputTask?.cancel()
        outputTask = nil
        errorTask?.cancel()
        errorTask = nil
        killTask?.cancel()
        killTask = nil
        download = nil
        if cancelled || (status == 0 && kokoro.isInstalled) {
            state = .idle
        } else {
            state = .failed(lastError ?? "安装脚本退出（\(status)）")
        }
        if kokoro.isInstalled { SentenceSpeaker.shared.resetFailures() }
    }
}

extension KokoroInstaller.State {
    var progress: KokoroInstaller.Progress? {
        if case let .installing(progress) = self { return progress }
        return nil
    }
}
