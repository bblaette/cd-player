import Foundation

/// Adaptive poller: polls slowly by default and switches to a fast interval while
/// a change is expected. Each expectation carries a condition and a deadline; the
/// fast phase ends as soon as all conditions are met (or have expired).
///
/// - Only one poll runs at a time, so results can never arrive out of order.
/// - The timer runs in `.common` run loop mode, so it keeps firing while a menu is open.
@MainActor
final class Poller {
    typealias Condition = @MainActor () -> Bool

    private struct Expectation {
        let condition: Condition
        let deadline: Date
        /// Only evaluate on polls started after the expectation was registered,
        /// so an in-flight poll with stale data can't satisfy it.
        let firstValidPoll: Int
    }

    let baseInterval: TimeInterval
    let fastInterval: TimeInterval

    private let work: @MainActor () async -> Void
    private var timer: Timer?
    private var currentInterval: TimeInterval = 0
    private var expectations: [Expectation] = []

    private var inFlight = false
    private var pollAgainWhenDone = false
    private var pollsStarted = 0

    var isFast: Bool { !expectations.isEmpty }

    init(baseInterval: TimeInterval, fastInterval: TimeInterval, work: @escaping @MainActor () async -> Void) {
        self.baseInterval = baseInterval
        self.fastInterval = fastInterval
        self.work = work
    }

    deinit {
        timer?.invalidate()
    }

    /// Start periodic polling (with an immediate first poll).
    func start() {
        schedule(interval: baseInterval)
        pollNow()
    }

    /// Poll as soon as possible. If a poll is in flight, another one follows right after it,
    /// so the caller is guaranteed to see data fetched after this call.
    func pollNow() {
        if inFlight {
            pollAgainWhenDone = true
            return
        }
        runPoll()
    }

    /// Poll fast until `condition` holds, for at most `maxDuration` seconds.
    func expect(within maxDuration: TimeInterval, until condition: @escaping Condition) {
        expectations.append(Expectation(
            condition: condition,
            deadline: Date().addingTimeInterval(maxDuration),
            firstValidPoll: pollsStarted + 1
        ))
        schedule(interval: fastInterval)
        pollNow()
    }

    // MARK: - Private

    private func timerFired() {
        // Timer ticks are skipped while a poll is still running (no queueing).
        guard !inFlight else { return }
        runPoll()
    }

    private func runPoll() {
        inFlight = true
        pollsStarted += 1
        let pollNumber = pollsStarted
        Task { @MainActor in
            await work()
            inFlight = false
            evaluateExpectations(afterPoll: pollNumber)
            if pollAgainWhenDone {
                pollAgainWhenDone = false
                runPoll()
            }
        }
    }

    private func evaluateExpectations(afterPoll pollNumber: Int) {
        guard !expectations.isEmpty else { return }
        let now = Date()
        expectations.removeAll { exp in
            now >= exp.deadline || (pollNumber >= exp.firstValidPoll && exp.condition())
        }
        if expectations.isEmpty {
            schedule(interval: baseInterval)
        }
    }

    private func schedule(interval: TimeInterval) {
        guard interval != currentInterval || timer == nil else { return }
        timer?.invalidate()
        currentInterval = interval
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.timerFired()
            }
        }
        t.tolerance = interval * 0.1
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
}

/// Shared clock for the "in progress" animation (◐ / ◑ alternating every 0.5 s).
/// Only ticks while something is in progress; runs in `.common` mode so it also
/// animates while a menu is open.
@MainActor
final class ProgressClock: ObservableObject {
    static let shared = ProgressClock()

    @Published private(set) var frame = 0
    private var timer: Timer?

    /// Current animation symbol
    var symbol: String { frame % 2 == 0 ? "◐" : "◑" }

    func setActive(_ active: Bool) {
        if active, timer == nil {
            let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in self?.frame &+= 1 }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } else if !active, let t = timer {
            t.invalidate()
            timer = nil
        }
    }
}
