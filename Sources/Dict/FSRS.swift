import Foundation

/// Pure FSRS-5 scheduling at 90% desired retention, without interval fuzz.
/// Learning uses 1 minute / 10 minutes; relearning uses a single 10-minute step.
/// A day is exactly 86,400 seconds (not a calendar day); review intervals are
/// rounded to whole days and bounded to 1...36,500 days.
enum FSRS {
    enum Rating: Int, Codable, Sendable, CaseIterable {
        case again = 1, hard, good, easy
    }

    enum State: Int, Codable, Sendable {
        case new = 0, learning, review, relearning
    }

    struct CardState: Codable, Equatable, Sendable {
        var state: State
        var step: Int
        var stability: Double?
        var difficulty: Double?
        var due: Date
        var lastReview: Date?
        var reps: Int
        var lapses: Int

        init(state: State = .new, step: Int = 0, stability: Double? = nil,
             difficulty: Double? = nil, due: Date = Date(timeIntervalSince1970: 0),
             lastReview: Date? = nil, reps: Int = 0, lapses: Int = 0) {
            self.state = state
            self.step = step
            self.stability = stability
            self.difficulty = difficulty
            self.due = due
            self.lastReview = lastReview
            self.reps = reps
            self.lapses = lapses
        }
    }

    struct LogEntry: Codable, Equatable, Sendable {
        /// Whole elapsed 24-hour days since the preceding review (zero initially).
        var elapsedDays: Double
        /// Actual scheduled delay in days, including fractional learning steps.
        var scheduledDays: Double
        var rating: Rating
        var reviewedAt: Date
    }

    private static let weights: [Double] = [
        0.40255, 1.18385, 3.173, 15.69105, 7.1949, 0.5345, 1.4604,
        0.0046, 1.54575, 0.1192, 1.01925, 1.9395, 0.11, 0.29605,
        2.2698, 0.2315, 2.9898, 0.51655, 0.6621,
    ]
    static let desiredRetention = 0.90
    private static let day: TimeInterval = 86_400
    private static let learningSteps: [TimeInterval] = [60, 600]
    private static let relearningSteps: [TimeInterval] = [600]

    static func schedule(_ card: CardState, rating: Rating, now: Date)
        -> (nextState: CardState, logEntry: LogEntry, scheduledInterval: TimeInterval) {
        let elapsed = card.lastReview.map { max(0, floor(now.timeIntervalSince($0) / day)) } ?? 0
        var next = card
        let grade = Double(rating.rawValue)
        if card.state == .new || card.stability == nil || card.difficulty == nil {
            next.stability = max(weights[rating.rawValue - 1], 0.1)
            next.difficulty = initialDifficulty(rating)
        } else if let stability = card.stability, let difficulty = card.difficulty {
            let s = max(stability, 0.1)
            let d = min(10, max(1, difficulty))
            let delta = -weights[6] * (grade - 3)
            let damped = d + delta * (10 - d) / 9
            next.difficulty = min(10, max(1,
                weights[7] * initialDifficulty(.easy) + (1 - weights[7]) * damped))
            if elapsed == 0 {
                next.stability = s * exp(weights[17] * (grade - 3 + weights[18]))
            } else {
                let retrievability = pow(1 + (19.0 / 81.0) * elapsed / s, -0.5)
                if rating == .again {
                    let forgotten = weights[11] * pow(d, -weights[12])
                        * (pow(s + 1, weights[13]) - 1)
                        * exp((1 - retrievability) * weights[14])
                    next.stability = min(forgotten, s / exp(weights[17] * weights[18]))
                } else {
                    let hardPenalty = rating == .hard ? weights[15] : 1
                    let easyBonus = rating == .easy ? weights[16] : 1
                    next.stability = s * (1 + exp(weights[8]) * (11 - d)
                        * pow(s, -weights[9]) * (exp((1 - retrievability) * weights[10]) - 1)
                        * hardPenalty * easyBonus)
                }
            }
            next.stability = max(0.1, next.stability ?? 0.1)
        }

        let interval: TimeInterval
        switch card.state {
        case .new, .learning:
            next.state = .learning
            interval = stepInterval(&next, rating: rating, steps: learningSteps)
        case .relearning:
            interval = stepInterval(&next, rating: rating, steps: relearningSteps)
        case .review:
            next.step = 0
            if rating == .again {
                next.lapses += 1
                next.state = .relearning
                interval = relearningSteps[0]
            } else {
                interval = reviewInterval(next.stability ?? 0.1)
            }
        }
        next.reps += 1
        next.lastReview = now
        next.due = now.addingTimeInterval(interval)
        let log = LogEntry(elapsedDays: elapsed, scheduledDays: interval / day,
                           rating: rating, reviewedAt: now)
        return (next, log, interval)
    }

    static func preview(_ card: CardState, now: Date) -> [Rating: TimeInterval] {
        Dictionary(uniqueKeysWithValues: Rating.allCases.map {
            ($0, schedule(card, rating: $0, now: now).scheduledInterval)
        })
    }

    private static func initialDifficulty(_ rating: Rating) -> Double {
        min(10, max(1, weights[4] - exp(weights[5] * Double(rating.rawValue - 1)) + 1))
    }

    private static func reviewInterval(_ stability: Double) -> TimeInterval {
        // With decay -0.5 and retention 0.90, the inverted forgetting curve
        // gives an interval exactly equal to stability (in days).
        let interval = stability / (19.0 / 81.0) * (pow(desiredRetention, -2) - 1)
        return min(36_500, max(1, interval.rounded())) * day
    }

    private static func stepInterval(_ card: inout CardState, rating: Rating,
                                     steps: [TimeInterval]) -> TimeInterval {
        let step = max(0, card.step)
        if rating == .easy || (step >= steps.count && rating != .again) {
            card.state = .review
            card.step = 0
            return reviewInterval(card.stability ?? 0.1)
        }
        switch rating {
        case .again:
            card.step = 0
            return steps[0]
        case .hard:
            card.step = step
            return step == 0
                ? (steps.count > 1 ? (steps[0] + steps[1]) / 2 : steps[0] * 1.5)
                : steps[step]
        case .good:
            if step + 1 < steps.count {
                card.step = step + 1
                return steps[card.step]
            }
            card.state = .review
            card.step = 0
            return reviewInterval(card.stability ?? 0.1)
        case .easy:
            // Handled above, alongside graduation from an obsolete step.
            return reviewInterval(card.stability ?? 0.1)
        }
    }
}
