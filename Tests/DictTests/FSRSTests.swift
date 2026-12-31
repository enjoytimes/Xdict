import XCTest
import SQLite3
import Testing
@testable import Dict

@MainActor
struct FSRSTestsStorage {
    let temp = TemporaryDirectory()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var url: URL { temp.url.appendingPathComponent("history.sqlite") }

    func connection(_ body: (OpaquePointer?) throws -> Void) rethrows {
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try body(db)
    }
    func sql(_ db: OpaquePointer?, _ text: String) {
        #expect(sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK)
    }
    func scalar(_ query: String) -> String? {
        var value: String?
        connection { db in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return }
            value = String(cString: text)
        }
        return value
    }
    func entry(_ store: HistoryStore) throws -> HistoryEntry {
        let sentence = SentenceContext(sentence: "They record a record.", target: NSRange(location: 5, length: 6), complete: true)
        let id = try #require(store.begin(query: "record", sentence: sentence, at: now))
        store.update(id, with: LookupSnapshot(context: .init(sentence: sentence.sentence, location: 5, length: 6,
                                                           meaningZh: "记录", sentenceZh: "他们录制一张唱片。")))
        return try #require(store.entries.first { $0.id == id })
    }

    @Test func migrationFromV3PreservesEntriesAndCreatesReviewSchema() throws {
        var old: HistoryEntry!
        do { let store = HistoryStore(url: url, now: { now }); old = try entry(store) }
        connection { db in
            sql(db, "DROP TABLE review_log; DROP TABLE review_cards; PRAGMA user_version = 3")
        }
        let migrated = HistoryStore(url: url, now: { now })
        #expect(migrated.failure == nil)
        #expect(migrated.entries == [old])
        #expect(scalar("PRAGMA user_version") == "4")
        #expect(scalar("SELECT count(*) FROM review_cards") == "0")
        #expect(scalar("SELECT count(*) FROM review_log") == "0")
        #expect(migrated.enrollReviewCard(from: old) != nil)
    }

    @Test func migrationFailureRollsBackTablesAndVersion() {
        connection { db in
            sql(db, "CREATE TABLE entries(id TEXT PRIMARY KEY, date REAL NOT NULL, entry BLOB NOT NULL, favorite INTEGER NOT NULL DEFAULT 0); CREATE VIEW review_log AS SELECT 1 AS bad; PRAGMA user_version = 3")
        }
        let store = HistoryStore(url: url, now: { now })
        #expect(store.failure != nil)
        #expect(scalar("PRAGMA user_version") == "3")
        #expect(scalar("SELECT count(*) FROM sqlite_master WHERE name='review_cards'") == "0")
    }

    @Test func enrollmentDeduplicatesByWordSentenceAndPosition() throws {
        let store = HistoryStore(url: url, now: { now })
        let source = try entry(store)
        let card = try #require(store.enrollReviewCard(from: source))
        var repeated = source
        repeated.id = UUID()
        repeated.query = " RECORD "
        #expect(store.enrollReviewCard(from: repeated)?.id == card.id)
        #expect(store.isEnrolledForReview(repeated))
        repeated.context?.location = 14
        #expect(store.enrollReviewCard(from: repeated)?.id != card.id)
        #expect(store.dueReviewCards(at: now).count == 2)
        #expect(scalar("SELECT count(*) FROM review_cards") == "2")
    }

    @Test func missingMeaningAndLocalAppleProseAreNeverEnrolled() throws {
        let store = HistoryStore(url: url, now: { now })
        var source = try entry(store)
        source.context?.meaningZh = ""
        source.explanation = "dictionary verbatim prose"
        source.explanationTitle = "本地词典"
        #expect(store.enrollReviewCard(from: source) == nil)
        source.context?.sense = .init(headword: "record", partOfSpeech: "verb", text: "verbatim sense", source: "Apple", isPhrase: false)
        source.explanation = ""
        #expect(store.enrollReviewCard(from: source) == nil)
        source.explanation = "模型解释"
        source.explanationTitle = "模型释义"
        #expect(store.enrollReviewCard(from: source)?.meaning == "模型解释")
    }

    @Test func clearHistoryLeavesCardAndNullsForeignKeyEvenAfterUndo() throws {
        let store = HistoryStore(url: url, now: { now })
        let card = try #require(store.enrollReviewCard(from: try entry(store)))
        #expect(store.submitReview(cardID: card.id, rating: .good, at: now) != nil)
        store.clearHistory()
        #expect(store.entries.isEmpty)
        let restored = try #require(store.undoLastReview())
        #expect(restored.entryID == nil)
        #expect(restored.scheduling == card.scheduling)
        #expect(store.dueReviewCards(at: now).first?.id == card.id)
        #expect(scalar("SELECT entry_id IS NULL FROM review_cards") == "1")
    }

    @Test func submitAndUndoRestoreExactlyAndBreakTiesByInsertionOrder() throws {
        let store = HistoryStore(url: url, now: { now })
        let original = try #require(store.enrollReviewCard(from: try entry(store)))
        let graded = try #require(store.submitReview(cardID: original.id, rating: .good, at: now))
        #expect(graded.scheduling.reps == 1)
        #expect(scalar("SELECT count(*) FROM review_log") == "1")
        #expect(store.submitReview(cardID: original.id, rating: .easy, at: now) != nil)
        #expect(store.undoLastReview() == graded)
        #expect(store.undoLastReview() == original)
        #expect(scalar("SELECT count(*) FROM review_log") == "0")
        #expect(store.undoLastReview() == nil)
    }

    @Test func failedLogInsertAndFailedUndoLeaveEverythingUnchanged() throws {
        let store = HistoryStore(url: url, now: { now })
        let original = try #require(store.enrollReviewCard(from: try entry(store)))
        store.writeFault = { $0.contains("INSERT INTO review_log") }
        #expect(store.submitReview(cardID: original.id, rating: .good, at: now) == nil)
        #expect(store.dueReviewCards(at: now) == [original])
        #expect(scalar("SELECT count(*) FROM review_log") == "0")
        store.writeFault = nil
        let graded = try #require(store.submitReview(cardID: original.id, rating: .again, at: now))
        store.writeFault = { $0.contains("DELETE FROM review_log") }
        #expect(store.undoLastReview() == nil)
        #expect(store.dueReviewCards(at: now.addingTimeInterval(60)) == [graded])
        #expect(scalar("SELECT count(*) FROM review_log") == "1")
        store.writeFault = nil
        #expect(store.undoLastReview() == original)
    }

    @Test func suspendResumeAndDueBoundaryFilterWithoutChangingMemory() throws {
        let store = HistoryStore(url: url, now: { now })
        let original = try #require(store.enrollReviewCard(from: try entry(store)))
        store.setReviewCardSuspended(cardID: original.id, suspended: true)
        #expect(store.dueReviewCards(at: now).isEmpty)
        #expect(store.submitReview(cardID: original.id, rating: .good, at: now) == nil)
        store.setReviewCardSuspended(cardID: original.id, suspended: false)
        #expect(store.dueReviewCards(at: now) == [original])
        let graded = try #require(store.submitReview(cardID: original.id, rating: .again, at: now))
        #expect(store.dueReviewCards(at: graded.scheduling.due.addingTimeInterval(-1)).isEmpty)
        #expect(store.dueReviewCards(at: graded.scheduling.due) == [graded])
        let reopened = HistoryStore(url: url, now: { now })
        #expect(reopened.dueReviewCards(at: graded.scheduling.due) == [graded])
    }
}

final class FSRSTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let day: TimeInterval = 86_400

    func testDefaultCardAndRawValues() {
        let card = FSRS.CardState()
        XCTAssertEqual(card.state, .new)
        XCTAssertEqual(card.step, 0)
        XCTAssertNil(card.stability)
        XCTAssertNil(card.difficulty)
        XCTAssertNil(card.lastReview)
        XCTAssertEqual(card.due, Date(timeIntervalSince1970: 0))
        XCTAssertEqual(card.reps, 0)
        XCTAssertEqual(card.lapses, 0)
        XCTAssertEqual(FSRS.Rating.allCases.map(\.rawValue), [1, 2, 3, 4])
        XCTAssertEqual([FSRS.State.new, .learning, .review, .relearning].map(\.rawValue), [0, 1, 2, 3])
        XCTAssertEqual(FSRS.CardState(due: now).due, now)
    }

    func testNewCardInitialMemoryAndLearningDelays() throws {
        let stabilities = [0.40255, 1.18385, 3.173, 15.69105]
        let difficulties = [7.1949, 6.488305268471453, 5.282434422319005, 3.2245015893713678]
        let intervals: [TimeInterval] = [60, 330, 600, 16 * day]
        for (index, rating) in FSRS.Rating.allCases.enumerated() {
            let result = FSRS.schedule(.init(), rating: rating, now: now)
            XCTAssertEqual(try XCTUnwrap(result.nextState.stability), stabilities[index], accuracy: 1e-10)
            XCTAssertEqual(try XCTUnwrap(result.nextState.difficulty), difficulties[index], accuracy: 1e-10)
            XCTAssertEqual(result.scheduledInterval, intervals[index])
            XCTAssertEqual(result.nextState.state, rating == .easy ? .review : .learning)
            XCTAssertEqual(result.nextState.step, rating == .good ? 1 : 0)
            XCTAssertEqual(result.nextState.reps, 1)
            XCTAssertEqual(result.nextState.lapses, 0)
            XCTAssertEqual(result.nextState.lastReview, now)
            XCTAssertEqual(result.nextState.due, now.addingTimeInterval(intervals[index]))
            XCTAssertEqual(result.logEntry.elapsedDays, 0)
            XCTAssertEqual(result.logEntry.scheduledDays, intervals[index] / day)
            XCTAssertEqual(result.logEntry.rating, rating)
            XCTAssertEqual(result.logEntry.reviewedAt, now)
        }
    }

    func testLearningStepsRepeatResetAndGraduate() {
        let first = FSRS.schedule(.init(), rating: .good, now: now).nextState
        let later = now.addingTimeInterval(600)
        let again = FSRS.schedule(first, rating: .again, now: later)
        XCTAssertEqual(again.nextState.state, .learning)
        XCTAssertEqual(again.nextState.step, 0)
        XCTAssertEqual(again.scheduledInterval, 60)
        let hard = FSRS.schedule(first, rating: .hard, now: later)
        XCTAssertEqual(hard.nextState.step, 1)
        XCTAssertEqual(hard.scheduledInterval, 600)
        for rating in [FSRS.Rating.good, .easy] {
            let graduate = FSRS.schedule(first, rating: rating, now: later)
            XCTAssertEqual(graduate.nextState.state, .review)
            XCTAssertEqual(graduate.nextState.step, 0)
            XCTAssertGreaterThanOrEqual(graduate.scheduledInterval, day)
        }
    }

    func testReviewGoldenMemoryUpdates() throws {
        let card = reviewCard()
        let difficulties = [6.607035107311108, 5.7994339073111085, 4.991832707311108, 4.184231507311108]
        let stabilities = [2.107696257677866, 15.31391211425268, 32.954263992452184, 78.62865848463353]
        let intervals: [TimeInterval] = [600, 15 * day, 33 * day, 79 * day]
        for (index, rating) in FSRS.Rating.allCases.enumerated() {
            let result = FSRS.schedule(card, rating: rating, now: now)
            XCTAssertEqual(try XCTUnwrap(result.nextState.difficulty), difficulties[index], accuracy: 1e-10)
            XCTAssertEqual(try XCTUnwrap(result.nextState.stability), stabilities[index], accuracy: 1e-10)
            XCTAssertEqual(result.scheduledInterval, intervals[index])
            XCTAssertEqual(result.nextState.state, rating == .again ? .relearning : .review)
            XCTAssertEqual(result.nextState.reps, 13)
            XCTAssertEqual(result.nextState.lapses, rating == .again ? 3 : 2)
            XCTAssertEqual(result.logEntry.elapsedDays, 10)
        }
    }

    func testRelearningStepAndGraduationDoNotCountAnotherLapse() {
        let lapsed = FSRS.schedule(reviewCard(), rating: .again, now: now).nextState
        let later = now.addingTimeInterval(600)
        for (rating, delay) in [(FSRS.Rating.again, 600.0), (.hard, 900.0)] {
            let result = FSRS.schedule(lapsed, rating: rating, now: later)
            XCTAssertEqual(result.nextState.state, .relearning)
            XCTAssertEqual(result.nextState.step, 0)
            XCTAssertEqual(result.nextState.lapses, 3)
            XCTAssertEqual(result.scheduledInterval, delay)
        }
        for rating in [FSRS.Rating.good, .easy] {
            let result = FSRS.schedule(lapsed, rating: rating, now: later)
            XCTAssertEqual(result.nextState.state, .review)
            XCTAssertEqual(result.nextState.step, 0)
            XCTAssertEqual(result.nextState.lapses, 3)
            XCTAssertGreaterThanOrEqual(result.scheduledInterval, day)
        }
    }

    func testSameDayUsesShortTermStabilityAndWholeElapsedDays() throws {
        var card = reviewCard()
        card.lastReview = now.addingTimeInterval(-day + 1)
        let result = FSRS.schedule(card, rating: .good, now: now)
        XCTAssertEqual(result.logEntry.elapsedDays, 0)
        XCTAssertEqual(try XCTUnwrap(result.nextState.stability), 14.077712147375411, accuracy: 1e-10)
        XCTAssertEqual(result.scheduledInterval, 14 * day)
        card.lastReview = now.addingTimeInterval(-day)
        XCTAssertEqual(FSRS.schedule(card, rating: .good, now: now).logEntry.elapsedDays, 1)
        card.lastReview = now.addingTimeInterval(60)
        let future = FSRS.schedule(card, rating: .good, now: now)
        XCTAssertEqual(future.logEntry.elapsedDays, 0)
        XCTAssertEqual(future.nextState.stability, result.nextState.stability)
    }

    func testIntervalsAndMemoryAreBounded() throws {
        for stability in [0.1, 1_000_000.0] {
            for difficulty in [1.0, 10.0] {
                var card = reviewCard()
                card.stability = stability
                card.difficulty = difficulty
                for rating in FSRS.Rating.allCases {
                    let result = FSRS.schedule(card, rating: rating, now: now)
                    let d = try XCTUnwrap(result.nextState.difficulty)
                    XCTAssertGreaterThanOrEqual(d, 1)
                    XCTAssertLessThanOrEqual(d, 10)
                    XCTAssertGreaterThanOrEqual(try XCTUnwrap(result.nextState.stability), 0.1)
                    XCTAssertLessThanOrEqual(result.scheduledInterval, 36_500 * day)
                    if result.nextState.state == .review {
                        XCTAssertGreaterThanOrEqual(result.scheduledInterval, day)
                        XCTAssertEqual(result.scheduledInterval.truncatingRemainder(dividingBy: day), 0)
                    }
                }
            }
        }
        var tiny = reviewCard()
        tiny.stability = 0.1
        tiny.lastReview = now
        XCTAssertEqual(FSRS.schedule(tiny, rating: .hard, now: now).scheduledInterval, day)
        tiny.stability = 1_000_000
        XCTAssertEqual(FSRS.schedule(tiny, rating: .easy, now: now).scheduledInterval, 36_500 * day)
    }

    func testPreviewIsDeterministicMatchesScheduleAndDoesNotMutateInput() {
        let card = reviewCard()
        let original = card
        let preview = FSRS.preview(card, now: now)
        XCTAssertEqual(preview.count, 4)
        XCTAssertEqual(preview, FSRS.preview(card, now: now))
        for rating in FSRS.Rating.allCases {
            let first = FSRS.schedule(card, rating: rating, now: now)
            let second = FSRS.schedule(card, rating: rating, now: now)
            XCTAssertEqual(preview[rating], first.scheduledInterval)
            XCTAssertEqual(first.nextState, second.nextState)
            XCTAssertEqual(first.logEntry, second.logEntry)
        }
        XCTAssertEqual(card, original)
    }

    func testSchedulerValuesRoundTripAndAreSendable() throws {
        func requireSendable<T: Sendable>(_: T) {}
        let result = FSRS.schedule(reviewCard(), rating: .again, now: now)
        requireSendable(result.nextState)
        requireSendable(result.logEntry)
        requireSendable(FSRS.Rating.good)
        requireSendable(FSRS.State.review)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        XCTAssertEqual(try decoder.decode(FSRS.CardState.self, from: encoder.encode(result.nextState)), result.nextState)
        XCTAssertEqual(try decoder.decode(FSRS.CardState.self, from: encoder.encode(FSRS.CardState())), FSRS.CardState())
        XCTAssertEqual(try decoder.decode(FSRS.LogEntry.self, from: encoder.encode(result.logEntry)), result.logEntry)
    }

    func testRecallGrowthLapseDecayAndIntervalOrdering() throws {
        let card = reviewCard()
        let previews = FSRS.preview(card, now: now)
        XCTAssertLessThanOrEqual(try XCTUnwrap(previews[.again]), try XCTUnwrap(previews[.hard]))
        XCTAssertLessThanOrEqual(try XCTUnwrap(previews[.hard]), try XCTUnwrap(previews[.good]))
        XCTAssertLessThanOrEqual(try XCTUnwrap(previews[.good]), try XCTUnwrap(previews[.easy]))
        XCTAssertGreaterThan(try XCTUnwrap(FSRS.schedule(card, rating: .good, now: now).nextState.stability), 10)
        XCTAssertLessThan(try XCTUnwrap(FSRS.schedule(card, rating: .again, now: now).nextState.stability), 10)
    }

    private func reviewCard() -> FSRS.CardState {
        .init(state: .review, stability: 10, difficulty: 5, due: now,
              lastReview: now.addingTimeInterval(-10 * day), reps: 12, lapses: 2)
    }
}
