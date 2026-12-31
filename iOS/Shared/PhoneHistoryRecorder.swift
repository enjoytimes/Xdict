import Combine
import Foundation

/// Actor-isolated persistence, injectable so the extension's ordering can be tested without UIKit or a real database.
protocol PhoneHistoryWriting: Actor {
    func record(_ record: LookupHistoryRecord, at date: Date) async throws -> HistoryLookupWriter.Receipt
    func update(_ id: UUID, with snapshot: LookupSnapshot) async throws
    func setFavorite(_ id: UUID, _ favorite: Bool, at date: Date) async throws -> HistoryLookupWriter.Receipt
}

extension HistoryLookupWriter: PhoneHistoryWriting {}

/// Keeps SQLite off the main actor, and gives each lookup exactly one attempt to increment its history count.
/// All snapshots and favorite changes share one explicit drain; actor message scheduling alone is not our queue.
@MainActor
final class PhoneHistoryRecorder: ObservableObject {
    @Published private(set) var failure: String?
    @Published private(set) var entryID: UUID?
    @Published private(set) var isFavorite = false
    @Published private(set) var canToggleFavorite = false
    @Published private(set) var isSaving = false
    @Published private(set) var isClosing = false
    private(set) var requestID: Int?

    private struct Request {
        var pending: LookupHistoryRecord?
        var snapshotQueued = false
        var attemptedRecord = false
        var receipt: HistoryLookupWriter.Receipt?
        /// Record/update failures are terminal for this request; a failed favorite never blocks later snapshots.
        var failure: String?
        var favoriteFailure: String?
    }

    private enum Work {
        case snapshot(Int)
        case favorite(Int, Bool, CheckedContinuation<Void, Never>)
    }

    private let writer: (any PhoneHistoryWriting)?
    private let unavailableMessage: String
    private var requests: [Int: Request] = [:]
    private var queue: [Work] = []
    private var drainTask: Task<Void, Never>?
    private var inFlightID: Int?
    private var stopped = false
    private var flushWaiters: [UUID: (CheckedContinuation<Bool, Never>, Task<Void, Never>)] = [:]

    init(writer: (any PhoneHistoryWriting)?, unavailableMessage: String = "共享历史不可用，请检查 Dict 的共享配置") {
        self.writer = writer
        self.unavailableMessage = unavailableMessage
        if writer == nil { failure = unavailableMessage }
    }

    /// Called even before the new lookup has a recordable result, so an old star/error never belongs to a new word.
    func activate(requestID: Int) {
        guard !stopped, self.requestID.map({ requestID > $0 }) ?? true else { return }
        self.requestID = requestID
        if requests[requestID] == nil { requests[requestID] = Request() }
        publish()
    }

    func accept(requestID: Int, record: LookupHistoryRecord) {
        guard !stopped else { return }
        activate(requestID: requestID)
        // A retired request cannot be revived by a late callback.
        guard self.requestID == requestID, var request = requests[requestID], request.failure == nil, writer != nil else { return }
        if let previous = request.pending {
            var snapshot = previous.snapshot
            snapshot.coalesce(record.snapshot)
            request.pending = LookupHistoryRecord(query: record.query, sentence: record.sentence, snapshot: snapshot)
        } else {
            request.pending = record
        }
        if !request.snapshotQueued {
            request.snapshotQueued = true
            queue.append(.snapshot(requestID))
        }
        requests[requestID] = request
        startDrain()
    }

    func setFavorite(_ value: Bool) async {
        guard let requestID else { return }
        await setFavorite(value, for: requestID)
    }

    /// The button captures identity before creating its Task, so a delayed tap cannot star a different lookup.
    func setFavorite(_ value: Bool, for requestID: Int) async {
        guard !stopped, self.requestID == requestID, requests[requestID]?.receipt != nil,
              requests[requestID]?.failure == nil else { return }
        await withCheckedContinuation { continuation in
            queue.append(.favorite(requestID, value, continuation))
            startDrain()
        }
    }

    /// Seal input only after handing over the final, pre-cancellation snapshot.
    func closeInput() {
        isClosing = true
        stopped = true
    }

    /// Waits for all currently queued work, including snapshots coalesced while a write was suspended.
    func flush() async {
        while let drainTask { await drainTask.value }
    }

    /// A shutdown budget, not a task-group race: returning on timeout never waits for a blocked SQLite call.
    /// SQLite's own busy timeout bounds the in-flight call; queued writes are abandoned after the deadline.
    func flush(timeout: Duration) async -> Bool {
        guard drainTask != nil else { return true }
        let id = UUID()
        return await withCheckedContinuation { continuation in
            let timer = Task { [weak self] in
                do { try await Task.sleep(for: timeout) } catch { return }
                guard let self else { return }
                self.stopPendingWrites()
                self.finishFlush(id, drained: false)
            }
            flushWaiters[id] = (continuation, timer)
        }
    }

    private func startDrain() {
        guard drainTask == nil else { publish(); return }
        drainTask = Task { [self] in await drain() }
        publish()
    }

    private func drain() async {
        while !queue.isEmpty {
            let work = queue.removeFirst()
            switch work {
            case let .snapshot(id), let .favorite(id, _, _): inFlightID = id
            }
            publish()
            switch work {
            case let .snapshot(id):
                guard var request = requests[id] else { continue }
                request.snapshotQueued = false
                let pending = request.pending
                request.pending = nil
                let shouldRecord = !request.attemptedRecord
                request.attemptedRecord = true
                requests[id] = request
                guard request.failure == nil, let pending, let writer else { continue }
                do {
                    if shouldRecord {
                        let receipt = try await writer.record(pending, at: Date())
                        requests[id]?.receipt = receipt
                    } else if let receipt = request.receipt {
                        try await writer.update(receipt.id, with: pending.snapshot)
                    }
                } catch {
                    // Never retry record on a chunk: a failed/uncertain write must not count the lookup twice.
                    requests[id]?.failure = "本次查词未保存：\(error.localizedDescription)"
                    requests[id]?.pending = nil
                }
            case let .favorite(id, value, continuation):
                if let request = requests[id], request.failure == nil, let receipt = request.receipt, let writer {
                    do {
                        // Do not hold a dictionary subscript's modify accessor across suspension: accept/activate
                        // can insert a request and reallocate its storage while the actor call is in flight.
                        let updated = try await writer.setFavorite(receipt.id, value, at: Date())
                        requests[id]?.receipt = updated
                        requests[id]?.favoriteFailure = nil
                    } catch {
                        requests[id]?.favoriteFailure = "收藏未保存：\(error.localizedDescription)"
                    }
                }
                continuation.resume()
            }
            publish()
        }
        inFlightID = nil
        drainTask = nil
        // Keep only the active lookup. The queue is empty, so no older operation can still need its state.
        requests = requests.filter { $0.key == requestID }
        publish()
        for id in Array(flushWaiters.keys) { finishFlush(id, drained: true) }
    }

    private func publish() {
        let request = requestID.flatMap { requests[$0] }
        entryID = request?.receipt?.id
        isFavorite = request?.receipt?.isFavorite ?? false
        canToggleFavorite = writer != nil && request?.receipt != nil && request?.failure == nil
        failure = writer == nil ? unavailableMessage : (request?.failure ?? request?.favoriteFailure)
        // An older lookup may still be draining, but it must not make the active lookup appear to be saving.
        isSaving = (inFlightID != nil && inFlightID == requestID) || queue.contains { work in
            switch work {
            case let .snapshot(id), let .favorite(id, _, _): return id == requestID
            }
        }
    }

    private func stopPendingWrites() {
        stopped = true
        for work in queue {
            if case let .favorite(_, _, continuation) = work { continuation.resume() }
        }
        queue.removeAll()
        for id in Array(requests.keys) {
            requests[id]?.pending = nil
            requests[id]?.snapshotQueued = false
        }
    }

    private func finishFlush(_ id: UUID, drained: Bool) {
        guard let (continuation, timer) = flushWaiters.removeValue(forKey: id) else { return }
        timer.cancel()
        continuation.resume(returning: drained)
    }
}
