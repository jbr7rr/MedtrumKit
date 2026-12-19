import Foundation
import LoopKit

class MedtrumDoseProgressReporter: DoseProgressTimerEstimator {
    // Below 1, so a dose the patch reported as fully delivered doesn't read as complete before the patch confirms it.
    // High enough for the "x of y U" display to round to the full amount.
    private static let maxUnconfirmedPercent = 0.999

    private struct Snapshot: Equatable {
        var deliveredUnits: Double
        var isFinished: Bool
    }

    private let dose: UnfinalizedDose
    private let units: Double
    private let snapshot: Locked<Snapshot>
    private let reportingQueue: DispatchQueue

    override var progress: DoseProgress {
        let snapshot = self.snapshot.value
        let percent = units > 0 ? min(snapshot.deliveredUnits / units, 1) : 1
        return DoseProgress(
            deliveredUnits: snapshot.deliveredUnits,
            percentComplete: snapshot.isFinished ? percent : min(percent, Self.maxUnconfirmedPercent)
        )
    }

    init(dose: UnfinalizedDose, reportingQueue: DispatchQueue) {
        self.dose = dose
        units = dose.value
        snapshot = Locked(Snapshot(deliveredUnits: dose.deliveredUnits, isFinished: false))
        self.reportingQueue = reportingQueue

        super.init(reportingQueue: reportingQueue)
    }

    func update() {
        let dose = self.dose.snapshot
        let isFinished = dose.isFinished
        let deliveredUnits = dose.deliveredUnits
        var changed = false
        snapshot.mutate { snapshot in
            let newSnapshot = Snapshot(
                deliveredUnits: isFinished ? deliveredUnits : max(snapshot.deliveredUnits, deliveredUnits),
                isFinished: isFinished
            )
            guard !snapshot.isFinished, snapshot != newSnapshot else { return }
            snapshot = newSnapshot
            changed = true
        }
        guard changed else { return }

        reportingQueue.async { [weak self] in
            self?.notify()
        }
    }

    override func timerParameters() -> (delay: TimeInterval, repeating: TimeInterval) {
        // updates are pushed by the pump manager; the timer required by the base class only re-reports the snapshot
        let interval = TimeInterval.seconds(30)
        return (delay: interval, repeating: interval)
    }
}
