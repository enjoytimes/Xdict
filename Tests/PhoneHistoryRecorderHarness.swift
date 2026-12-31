import Foundation

// Run with scripts/test-phone-history-recorder.sh. This compiles the real iOS coordinator on macOS,
// replacing only its database/domain dependencies; SwiftPM's macOS target intentionally excludes iOS/.
struct LookupSnapshot {
    var text: String
    var meaning: String = ""
    var translations: [String: String] = [:]
    // Mirrors only fields exercised here; the real coalesce helper has shared-core tests.
    mutating func coalesce(_ newer: Self) {
        if !newer.text.isEmpty { text = newer.text }
        if !newer.meaning.isEmpty { meaning = newer.meaning }
        translations.merge(newer.translations) { $1 }
    }
}
struct LookupHistoryRecord {
    var query: String = "test"
    var sentence: String? = nil
    var snapshot: LookupSnapshot
}
actor HistoryLookupWriter {
    struct Receipt { let id: UUID; let isFavorite: Bool }
    func record(_ record: LookupHistoryRecord, at date: Date) throws -> Receipt { .init(id: UUID(), isFavorite: false) }
    func update(_ id: UUID, with snapshot: LookupSnapshot) throws {}
    func setFavorite(_ id: UUID, _ favorite: Bool, at date: Date) throws -> Receipt { .init(id: id, isFavorite: favorite) }
}

actor FakeWriter: PhoneHistoryWriting {
    let firstID = UUID()
    let nextID = UUID()
    var events: [String] = []
    var count = 0
    var updates: [LookupSnapshot] = []
    var failFavorite = false
    var favorite = false
    var hold = false
    var fail = false
    var started = false
    var startWaiters: [CheckedContinuation<Void, Never>] = []
    var releaseWaiter: CheckedContinuation<Void, Never>?
    var holdFavorite = false
    var favoriteStarted = false
    var favoriteStartWaiter: CheckedContinuation<Void, Never>?
    var favoriteReleaseWaiter: CheckedContinuation<Void, Never>?
    enum Failure: Error { case failed }

    init(hold: Bool = false, fail: Bool = false, holdFavorite: Bool = false, failFavorite: Bool = false) {
        self.hold = hold; self.fail = fail; self.holdFavorite = holdFavorite; self.failFavorite = failFavorite
    }
    func waitForFavoriteStart() async {
        if favoriteStarted { return }
        await withCheckedContinuation { favoriteStartWaiter = $0 }
    }
    func releaseFavorite() { favoriteReleaseWaiter?.resume(); favoriteReleaseWaiter = nil }
    func waitForStart() async {
        if started { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }
    func release() { releaseWaiter?.resume(); releaseWaiter = nil }
    func record(_ record: LookupHistoryRecord, at date: Date) async throws -> HistoryLookupWriter.Receipt {
        count += 1
        let id = count == 1 ? firstID : nextID
        events.append("record:\(record.snapshot.text)")
        started = true
        startWaiters.forEach { $0.resume() }; startWaiters.removeAll()
        if hold && count == 1 { await withCheckedContinuation { releaseWaiter = $0 } }
        if fail { throw Failure.failed }
        return .init(id: id, isFavorite: favorite)
    }
    func update(_ id: UUID, with snapshot: LookupSnapshot) async throws {
        events.append("update:\(snapshot.text)")
        updates.append(snapshot)
    }
    func setFavorite(_ id: UUID, _ favorite: Bool, at date: Date) async throws -> HistoryLookupWriter.Receipt {
        events.append("favorite:\(favorite)")
        favoriteStarted = true
        favoriteStartWaiter?.resume(); favoriteStartWaiter = nil
        if holdFavorite { await withCheckedContinuation { favoriteReleaseWaiter = $0 } }
        if failFavorite { throw Failure.failed }
        self.favorite = favorite
        return .init(id: id, isFavorite: favorite)
    }
}

@main struct Harness {
    @MainActor static func main() async {
        func record(_ text: String) -> LookupHistoryRecord { .init(snapshot: .init(text: text)) }
        func require(_ value: Bool, _ message: String) { precondition(value, message) }
        do {
            let writer = FakeWriter(hold: true)
            let recorder = PhoneHistoryRecorder(writer: writer)
            recorder.accept(requestID: 1, record: record("first"))
            await writer.waitForStart()
            recorder.accept(requestID: 1, record: record("middle"))
            recorder.accept(requestID: 1, record: record("last"))
            await writer.release()
            await recorder.flush()
            require(await writer.events == ["record:first", "update:last"], "coalesces pending chunks and records once")
            require(!recorder.isSaving && recorder.entryID == writer.firstID, "receipt and idle UI")
            await recorder.setFavorite(true)
            require(recorder.isFavorite, "favorites receipt published")
            recorder.accept(requestID: 1, record: record("after-favorite"))
            await recorder.flush()
            require(await writer.events == ["record:first", "update:last", "favorite:true", "update:after-favorite"], "favorite/update order")
            require(recorder.isFavorite, "updates retain favorite")
            print("PASS coalescing, one record, serialized favorites")
        }
        do {
            let writer = FakeWriter(hold: true)
            let recorder = PhoneHistoryRecorder(writer: writer)
            recorder.accept(requestID: 4, record: record("old"))
            await writer.waitForStart()
            recorder.activate(requestID: 5)
            require(recorder.entryID == nil && !recorder.isSaving, "old pending work does not mark new UI saving")
            await writer.release()
            await recorder.flush()
            require(recorder.entryID == nil && recorder.failure == nil, "old completion cannot publish")
            recorder.accept(requestID: 4, record: record("late"))
            recorder.accept(requestID: 5, record: record("new"))
            await recorder.flush()
            require(await writer.events == ["record:old", "record:new"], "late old callbacks ignored")
            require(recorder.entryID == writer.nextID, "new receipt publishes")
            await recorder.setFavorite(true, for: 4)
            require(!(await writer.favorite), "delayed old favorite tap cannot affect new lookup")
            print("PASS old completion isolation, stale callbacks and stale favorite tap")
        }
        do {
            let writer = FakeWriter(holdFavorite: true)
            let recorder = PhoneHistoryRecorder(writer: writer)
            recorder.accept(requestID: 1, record: record("first"))
            await recorder.flush()
            let favoriteTask = Task { await recorder.setFavorite(true, for: 1) }
            await writer.waitForFavoriteStart()
            recorder.accept(requestID: 1, record: record("during-favorite"))
            require(await writer.events == ["record:first", "favorite:true"], "snapshot cannot overtake favorite")
            require(recorder.isSaving, "favorite write shows saving")
            recorder.activate(requestID: 2)
            await writer.releaseFavorite()
            await favoriteTask.value
            await recorder.flush()
            require(await writer.events == ["record:first", "favorite:true", "update:during-favorite"], "snapshot drains after favorite")
            require(!recorder.isFavorite && recorder.entryID == nil, "old favorite completion cannot update active UI")
            print("PASS suspended favorite/update ordering and old favorite isolation")
        }
        do {
            let writer = FakeWriter(hold: true)
            let recorder = PhoneHistoryRecorder(writer: writer)
            recorder.accept(requestID: 1, record: record("first"))
            await writer.waitForStart()
            recorder.accept(requestID: 1, record: .init(snapshot: .init(text: "answered", meaning: "chosen meaning", translations: ["a": "甲"])))
            recorder.accept(requestID: 1, record: .init(snapshot: .init(text: "dismiss", translations: ["b": "乙"])))
            recorder.closeInput()
            await writer.release()
            await recorder.flush()
            let updates = await writer.updates
            require(updates.count == 1 && updates[0].meaning == "chosen meaning", "pending answered context survives unanswered shutdown")
            require(updates[0].translations == ["a": "甲", "b": "乙"], "pending translations coalesce")
            require(await writer.count == 1, "coalescing never repeats record")
            print("PASS queued answer and translations survive shutdown coalescing")
        }
        do {
            let writer = FakeWriter(failFavorite: true)
            let recorder = PhoneHistoryRecorder(writer: writer)
            recorder.accept(requestID: 1, record: record("first"))
            await recorder.flush()
            await recorder.setFavorite(true)
            require(recorder.failure != nil && !recorder.isFavorite, "favorite failure visible without false favorite receipt")
            recorder.accept(requestID: 1, record: record("later"))
            await recorder.flush()
            require(await writer.events == ["record:first", "favorite:true", "update:later"], "favorite failure cannot block future snapshots")
            require(recorder.failure != nil, "snapshot success retains favorite failure warning")
            print("PASS favorite failure preserves subsequent snapshot writes and warning")
        }
        do {
            let writer = FakeWriter(fail: true)
            let recorder = PhoneHistoryRecorder(writer: writer)
            recorder.accept(requestID: 1, record: record("fails"))
            await recorder.flush()
            recorder.accept(requestID: 1, record: record("chunk"))
            await recorder.flush()
            require(await writer.count == 1, "failed record is not retried on chunk")
            require(recorder.failure != nil && recorder.entryID == nil, "failure visible")
            print("PASS failed record not retried")
        }
        do {
            let writer = FakeWriter(hold: true)
            let recorder = PhoneHistoryRecorder(writer: writer)
            recorder.accept(requestID: 1, record: record("first"))
            await writer.waitForStart()
            recorder.accept(requestID: 1, record: record("queued"))
            let drained = await recorder.flush(timeout: .milliseconds(5))
            require(!drained, "deadline returns without waiting on blocked writer")
            await writer.release()
            await recorder.flush()
            require(await writer.events == ["record:first"], "deadline discards queued writes")
            print("PASS bounded flush does not wait for blocked write")
        }
        do {
            let writer = FakeWriter()
            let recorder = PhoneHistoryRecorder(writer: writer)
            recorder.accept(requestID: 1, record: record("partial"))
            recorder.closeInput()
            recorder.accept(requestID: 2, record: record("ignored"))
            require(await recorder.flush(timeout: .seconds(1)), "close flush completes")
            require(await writer.events == ["record:partial"], "close saves partial and seals input")
            let unavailable = PhoneHistoryRecorder(writer: nil)
            unavailable.accept(requestID: 1, record: record("ignored"))
            require(unavailable.failure != nil && unavailable.entryID == nil, "shared configuration failure visible")
            print("PASS close input and unavailable shared configuration")
        }
    }
}
