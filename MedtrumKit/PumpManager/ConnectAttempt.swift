import Foundation

final class ConnectAttempt {
    enum Patience {
        /// Reported back once its own budget is spent, even though the connect lives on. What every
        /// real caller wants: the loop and the UI need an answer in bounded time.
        case bounded
        /// Waits for whatever actually resolves the attempt. For internal bookkeeping and log lines,
        /// which have no deadline to miss - handing those a budget makes the log announce that a
        /// reconnect failed while its connect is still pending and about to succeed.
        case untilResolved
    }

    private struct Waiter {
        let deadlineFrom: Date?
        let completion: (MedtrumConnectError?) -> Void

        init(patience: Patience, completion: @escaping (MedtrumConnectError?) -> Void) {
            deadlineFrom = patience == .bounded ? .now : nil
            self.completion = completion
        }
    }

    private var waiters: [Waiter]
    var timeout: Task<Void, Never>?
    var timeoutGeneration = 0
    private var reported = false

    var deadlineIsTerminal = false

    init(_ completion: @escaping (MedtrumConnectError?) -> Void, patience: Patience = .bounded) {
        waiters = [Waiter(patience: patience, completion: completion)]
    }

    func addCompletion(_ completion: @escaping (MedtrumConnectError?) -> Void, patience: Patience = .bounded) {
        waiters.append(Waiter(patience: patience, completion: completion))
    }

    func takeExpired(budget: TimeInterval, now: Date = .now) -> [(MedtrumConnectError?) -> Void] {
        let isExpired = { (waiter: Waiter) -> Bool in
            guard let deadlineFrom = waiter.deadlineFrom else {
                return false
            }

            return now.timeIntervalSince(deadlineFrom) >= budget
        }

        let expired = waiters.filter(isExpired)
        waiters.removeAll(where: isExpired)

        return expired.map(\.completion)
    }

    func nextDeadline(budget: TimeInterval, now: Date = .now) -> TimeInterval? {
        guard let earliest = waiters.compactMap(\.deadlineFrom).min() else {
            return nil
        }

        return max(0, budget - now.timeIntervalSince(earliest))
    }

    func takeCompletions() -> [(MedtrumConnectError?) -> Void] {
        let waiting = waiters.map(\.completion)
        waiters = []
        return waiting
    }

    func claim() -> Bool {
        guard !reported else {
            return false
        }

        reported = true
        timeout?.cancel()
        timeout = nil

        return true
    }
}
