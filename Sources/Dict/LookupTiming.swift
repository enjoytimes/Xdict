import Foundation

/// Monotonic timings only. Labels and stages are allowlisted: callers cannot put selected text,
/// prompts, model names, paths, credentials, or error descriptions into diagnostics.
final class LookupTiming: @unchecked Sendable {
    @TaskLocal static var current: LookupTiming?

    enum Path: String, Sendable { case appServerCold, appServerWarm, serverCooldown, execFallback }
    /// Codes describe observed protocol/transport outcomes, never inferred causes or raw server data.
    enum Reason: String, Sendable {
        case executableMissing, launchFailed, connectionClosed, initializeTimeout, configTimeout, threadTimeout
        case initializeRejected, configRejected, threadRejected, rpcRejected, requestTimeout
        case customProvider, customRouting, customInstructions, missingThread, isolationRejected
        case nonEphemeralThread, unexpectedInstructions, unexpectedModel
        case turnStartTimeout, turnTimeout, turnFailed, emptyResult, modelRerouted, preparationTimeout, unknown
    }
    private static let historyLock = NSLock()
    private static var history: [(UUID, String)] = []
    private static let stages: Set<String> = [
        "lookupStarted", "contextStarted", "gatherStarted", "gatherComplete", "readingsStarted", "readingsComplete",
        "preparationStarted", "preparationTimeout", "snapshotFrozen", "firstMeaning", "validated", "applied",
        "translationStarted", "firstOutput", "dictionaryReady", "complete", "cancelled", "failed",
        "processLaunched", "questionReady", "sent", "turnCompleted", "processExited", "threadReady",
        "completed", "serverReused", "serverReady", "execFallback", "serverProcessLaunched", "serverThreadReady",
        "serverSent", "execProcessLaunched", "execSent", "dictionaryFailed", "dictionaryTimeout"
    ]
    private let lock = NSLock()
    private let id = UUID()
    private let started = ProcessInfo.processInfo.systemUptime
    private var points: [(String, Double)] = []
    private var finished = false
    private var paths: [Path] = []
    private var reasons: [Reason] = []

    func record(path: Path) {
        lock.withLock { if !finished && !paths.contains(path) { paths.append(path) } }
    }

    func record(reason: Reason) {
        lock.withLock { if !finished && !reasons.contains(reason) { reasons.append(reason) } }
    }
    let label: String

    init(_ label: String) {
        switch label {
        case "context", "translation", "explanation", "definitions", "override", "Codex": self.label = label
        default: self.label = label.hasPrefix("Codex ") ? "Codex" : "lookup"
        }
    }

    func mark(_ stage: String) {
        guard Self.stages.contains(stage) else { return }
        lock.withLock {
            guard !finished, !points.contains(where: { $0.0 == stage }) else { return }
            points.append((stage, ProcessInfo.processInfo.systemUptime - started))
        }
    }

    var milliseconds: [String: Double] { lock.withLock { Dictionary(uniqueKeysWithValues: points.map { ($0.0, $0.1 * 1000) }) } }
    var summary: String { lock.withLock { line } }
    private var line: String {
        let metadata = paths.map { "path=\($0.rawValue)" } + reasons.map { "reason=\($0.rawValue)" }
        return label + ": " + (metadata + points.map { "\($0.0)=\(Int($0.1 * 1000))ms" }).joined(separator: ", ")
    }

    func finish(_ outcome: String) {
        guard ["complete", "applied", "cancelled", "failed"].contains(outcome) else { return }
        lock.withLock {
            guard !finished else { return }
            if !points.contains(where: { $0.0 == outcome }) {
                points.append((outcome, ProcessInfo.processInfo.systemUptime - started))
            }
            finished = true
            let summary = line
            Self.historyLock.withLock {
                Self.history.append((id, summary))
                if Self.history.count > 20 { Self.history.removeFirst(Self.history.count - 20) }
            }
        }
    }

    static var diagnostics: String { historyLock.withLock { history.map(\.1).joined(separator: "\n") } }
}
