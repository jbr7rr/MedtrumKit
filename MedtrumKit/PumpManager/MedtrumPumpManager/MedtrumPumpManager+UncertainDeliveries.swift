import Foundation

public extension MedtrumPumpManager {
    /// The settings screen keeps this many of them, the oldest settled going first
    internal static let uncertainDeliveriesKept = 20

    internal func noteUncertainDelivery(_ kind: UncertainDelivery.Kind, _ cause: UncertainDelivery.Cause, of dose: UnfinalizedDose) {
        guard !dose.isFinalized else {
            return
        }

        let key = UncertainDelivery.DoseKey(dose)
        let delivery = UncertainDelivery(
            kind: kind,
            cause: cause,
            sentAt: key.sentAt,
            amount: dose.value,
            duration: dose.type == .tempBasal ? dose.estimatedEndDate.timeIntervalSince(dose.startDate) : nil,
            notedAt: now()
        )
        state.mutateUncertainDeliveries { deliveries in
            if let index = deliveries.firstIndex(where: { $0.kind == kind && $0.isOf(key) && !$0.isSettled }) {
                if kind == .tempBasalCancel {
                    deliveries[index].cancelDidNotStop = false
                }
                if deliveries[index].cause == .stalled, cause != .stalled {
                    deliveries[index].cause = cause
                }
                return
            }
            deliveries.append(delivery)
            while deliveries.count > Self.uncertainDeliveriesKept {
                deliveries.remove(at: deliveries.firstIndex(where: \.isSettled) ?? 0)
            }
        }
    }

    internal func settleUncertainDeliveries(of dose: UnfinalizedDose, _ outcome: UncertainDelivery.Outcome) {
        let key = UncertainDelivery.DoseKey(dose)
        let final = dose.snapshot
        let settledAt = now()
        state.mutateUncertainDeliveries { deliveries in
            for index in deliveries.indices where !deliveries[index].isSettled && deliveries[index].isOf(key) {
                deliveries[index].outcome = outcome
                deliveries[index].settledAt = settledAt
                switch outcome {
                case .byRecord, .byEstimate:
                    deliveries[index].delivered = final.finalDeliveredUnits
                    deliveries[index].record = outcome == .byRecord && dose.type == .bolus ? final.recordSequence : nil
                case .neverRan:
                    deliveries[index].delivered = 0
                case .notConfirmed, .final, .untracked, .notCounted:
                    break
                }
            }
        }
    }

    internal func noteCancelDidNotStop(_ dose: UnfinalizedDose) {
        let key = UncertainDelivery.DoseKey(dose)
        state.mutateUncertainDeliveries { deliveries in
            for index in deliveries.indices
                where deliveries[index].kind == .tempBasalCancel && !deliveries[index].isSettled && deliveries[index].isOf(key)
            {
                deliveries[index].cancelDidNotStop = true
            }
        }
    }

    internal func noteBolusStalled(_ dose: UnfinalizedDose, for stalledFor: TimeInterval) {
        noteUncertainDelivery(.bolus, .stalled, of: dose)
        let key = UncertainDelivery.DoseKey(dose)
        state.mutateUncertainDeliveries { deliveries in
            for index in deliveries.indices
                where deliveries[index].kind == .bolus && !deliveries[index].isSettled && deliveries[index].isOf(key)
            {
                deliveries[index].stalledFor = max(deliveries[index].stalledFor ?? 0, stalledFor)
            }
        }
    }

    internal func noteBolusStallResumed(_ dose: UnfinalizedDose) {
        let key = UncertainDelivery.DoseKey(dose)
        state.mutateUncertainDeliveries { deliveries in
            for index in deliveries.indices
                where deliveries[index].kind == .bolus && deliveries[index].stalledFor != nil && deliveries[index].isOf(key)
            {
                deliveries[index].stallResumed = true
            }
        }
    }

    public func clearSettledUncertainDeliveries() {
        doseReportLock.withLock {
            state.mutateUncertainDeliveries { $0.removeAll(where: \.isSettled) }
        }
        notifyStateDidChange()
    }

    internal func noteUnansweredCancel(sentAt: Date) {
        let marked = doseReportLock.withLock { () -> Bool in
            guard state.basalDose.markStopUnanswered(at: sentAt) else {
                return false
            }
            noteUncertainDelivery(.tempBasalCancel, .unanswered, of: state.basalDose)
            return true
        }
        guard marked else {
            return
        }

        log.warning("The cancel of the temp basal of \(state.basalDose.startDate) went unanswered, it may have stopped")
        notifyStateDidChange()
    }
}
