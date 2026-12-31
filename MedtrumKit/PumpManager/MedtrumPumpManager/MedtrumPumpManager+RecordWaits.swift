import LoopKit

public extension MedtrumPumpManager {
    @discardableResult internal func finalizeOverdueAwaitingDoses() -> Int {
        let checkedAt = now()

        return doseReportLock.withLock { () -> Int in
            var settled = 0

            if let pending = state.unconfirmedTempBasal, !mayHaveSkippedRecord(of: pending) {
                let end = unconfirmedTempBasalEnd(pending)
                if RecordSyncer.fallbackRule(since: end, caughtUp: isCaughtUp(after: end), now: checkedAt) == .noRecord {
                    if let shownFrom = pending.snapshot.shownRunningFrom {
                        dropUnconfirmedTempBasalShownRunning(pending, from: shownFrom)
                    } else {
                        dropUnconfirmedTempBasal(
                            because: "no status showed it running and \(RecordSyncer.FallbackRule.noRecord.description) at the latest",
                            neverRan: true
                        )
                    }
                    settled += 1
                }
            }

            let open = settleOpenTempBasalEnds()

            let reading = pendingTempBasalEndStorage?.dose
            let overdue = state.awaitingRecord.compactMap { dose -> (dose: UnfinalizedDose, rule: RecordSyncer.FallbackRule)? in
                let snapshot = dose.snapshot
                guard !snapshot.isFinalized, !snapshot.endedOpen, dose !== reading, let finishedAt = snapshot.finishedAt,
                      let rule = RecordSyncer.fallbackRule(since: finishedAt, caughtUp: isCaughtUp(after: finishedAt), now: checkedAt)
                else {
                    return nil
                }
                return (dose, rule)
            }

            guard !overdue.isEmpty || !open.isEmpty else {
                return settled
            }

            let events = open + finalizeFromEstimate(overdue.map(\.dose)) { dose in
                overdue.first { $0.dose === dose }?.rule.description ?? "-"
            }
            emitPumpEvents(events)
            return settled + open.count + overdue.count
        }
    }

    internal func finalizeAllAwaitingDoses(because reason: String) -> [NewPumpEvent] {
        finalizeFromEstimate(state.awaitingRecord.filter { !$0.isFinalized }) { _ in reason }
    }

    private func finalizeFromEstimate(_ doses: [UnfinalizedDose], because reason: (UnfinalizedDose) -> String) -> [NewPumpEvent] {
        var events: [NewPumpEvent] = []

        for dose in doses {
            if dose.type == .tempBasal {
                events.append(contentsOf: estimateFinal(dose, because: reason(dose)).map { [$0] } ?? [])
                continue
            }

            let neverRan = unansweredBolusNeverRan(dose)
            let endedUnseen = Self.isReleasedDriversBolus(dose) && dose.snapshot.finishReason == .completionNotSeen &&
                dose.snapshot.confirmation == .confirmed
            if endedUnseen {
                noteUncertainDelivery(.bolus, .endNotSeen, of: dose)
            }
            guard let event = finalize(dose, deliveredUnits: neverRan ? 0 : nil, neverRan ? .neverRan : .byEstimate) else {
                continue
            }
            if endedUnseen {
                pumpDelegate.notify { delegate in
                    await delegate?.pumpManager(self, didError: .uncertainDelivery)
                }
            }

            let final = dose.snapshot
            log.warning(
                "Finalized the \(dose.type.rawValue) of \(dose.startDate) (\(final.finishReason?.rawValue ?? "-")) " +
                    "without its record, \(reason(dose)): \(final.finalDeliveredUnits ?? 0) U delivered, by our estimate"
            )

            if dose.type == .bolus, final.confirmation == .uncertain, dose.countsInFull(final), !neverRan {
                emitAlert(alertType: .bolusCountedAsDelivered(units: dose.value))
            }

            events.append(event)
        }

        return events
    }

    internal var hasPendingRecordWork: Bool {
        if doseReportLock.withLock({ isUnconfirmedFinalsResendDue }) {
            return true
        }

        let checkedAt = now()
        if state.syncedSequenceNumber < state.currentSequenceNumber, !isRightAfterACommand(at: checkedAt) {
            return true
        }

        let waitingSince = recordWaits(at: checkedAt)
        guard !waitingSince.isEmpty else {
            return false
        }

        return state.syncedSequenceNumber < state.currentSequenceNumber || waitingSince.contains {
            RecordSyncer.fallbackRule(since: $0, caughtUp: isCaughtUp(after: $0), now: checkedAt) != nil
        }
    }

    internal var newestRecordNamedForAwaitingDose: Int? {
        doseReportLock.withLock {
            state.awaitingRecord.filter { !$0.isFinalized }.compactMap(\.recordSequence).max()
        }
    }

    internal var awaitsRecordsWritten: Bool {
        state.syncedSequenceNumber < state.currentSequenceNumber && !recordWaits(at: now()).isEmpty
    }

    private func recordWaits(at checkedAt: Date) -> [Date] {
        var waitingSince = state.awaitingRecord.compactMap { dose -> Date? in
            let snapshot = dose.snapshot
            return snapshot.isFinalized || awaitsItsReadAfterTheCommand(snapshot, at: checkedAt) ? nil : snapshot.finishedAt
        }
        if let pending = state.unconfirmedTempBasal {
            waitingSince.append(unconfirmedTempBasalEnd(pending))
        }
        return waitingSince
    }

    internal func isCaughtUp(after end: Date, readThrough: Int? = nil) -> Bool {
        guard let confirmedAt = state.sequenceConfirmedAt else {
            return false
        }
        return (readThrough ?? state.syncedSequenceNumber) >= state.currentSequenceNumber && confirmedAt > end
    }

    internal var bolusesWithoutTheirAnsweredRecord: [UnfinalizedDose] {
        ([state.bolusDose].compactMap { $0 } + state.awaitingRecord).filter { dose in
            let snapshot = dose.snapshot
            return dose.type == .bolus && snapshot.recordSequence == nil && !snapshot.isFinalized
        }
    }

    internal var unansweredBoluses: [UnfinalizedDose] {
        ([state.bolusDose].compactMap { $0 } + state.awaitingRecord).filter { dose in
            let snapshot = dose.snapshot
            return dose.type == .bolus && snapshot.confirmation == .uncertain && snapshot.recordSequence == nil &&
                !snapshot.isFinalized
        }
    }

    internal func noteRecordRead(_ sequence: Int, requested: Int, isOurs: Bool) {
        guard isOurs, sequence == requested else {
            return
        }
        doseReportLock.withLock {
            for dose in unansweredBoluses where isNumberedOnThisPatch(dose.snapshot) {
                dose.noteRecordRead(sequence)
            }
        }
    }

    private func unansweredBolusNeverRan(_ dose: UnfinalizedDose) -> Bool {
        let snapshot = dose.snapshot
        guard dose.type == .bolus, snapshot.confirmation == .uncertain, snapshot.recordSequence == nil else {
            return false
        }

        let deadline = dose.deliveryDeadline(of: snapshot)
        let mayHaveRun: String
        if snapshot.finishReason != .completionNotSeen {
            mayHaveRun = "it was \(snapshot.finishReason?.rawValue ?? "not ended")"
        } else if snapshot.sequenceAtSend == nil {
            mayHaveRun = "the record known when it went out was not kept"
        } else if !isNumberedOnThisPatch(snapshot) {
            mayHaveRun = "the record known when it went out, #\(snapshot.sequenceAtSend ?? 0), is " +
                (snapshot.sequencePatchId.map { "patch \($0)'s, not this one's" } ?? "of no patch known, and no session runs")
        } else if now() < deadline {
            mayHaveRun = "it is not past its deadline"
        } else if !sequenceConfirmed(after: deadline, of: snapshot) {
            mayHaveRun = "the patch has not told its newest record since its deadline"
        } else if let sequenceAtSend = snapshot.sequenceAtSend, sequenceAtSend > state.currentSequenceNumber {
            mayHaveRun = "the record known when it went out, #\(sequenceAtSend), is past the patch's newest - another patch's"
        } else if let through = snapshot.recordsReadThrough ?? snapshot.sequenceAtSend, through < state.currentSequenceNumber {
            mayHaveRun = "records \(through + 1)...\(state.currentSequenceNumber) were not all read in order, it may be one of them"
        } else if let possible = snapshot.possibleRecord {
            mayHaveRun = "record \(possible) could be its"
        } else {
            log.warning(
                "The bolus of \(dose.startDate) whose command went unanswered never ran: no record past " +
                    "\(snapshot.sequenceAtSend.map(String.init) ?? "-") up to \(state.currentSequenceNumber) is its - 0 U"
            )
            return true
        }

        log.warning("The bolus of \(dose.startDate) whose command went unanswered may have run, \(mayHaveRun): counted in full")
        return false
    }

    private func sequenceConfirmed(after deadline: Date, of snapshot: UnfinalizedDose.State) -> Bool {
        guard let confirmed = state.sequenceConfirmedInThisRun else {
            return false
        }
        if let sentUptime = snapshot.sentUptime, let sentAt = snapshot.sentAt {
            return confirmed.uptime > sentUptime + deadline.timeIntervalSince(sentAt)
        }
        return confirmed.at > deadline
    }

    internal func isNumberedOnThisPatch(_ snapshot: UnfinalizedDose.State) -> Bool {
        guard !state.patchSessionEnded else {
            return false
        }
        guard let patchId = snapshot.sequencePatchId else {
            return true
        }
        return state.recordNumbersPatchId == patchId
    }

    internal func noteSkippedRecord(_ sequence: Int) {
        doseReportLock.withLock {
            guard let pending = state.unconfirmedTempBasal, sequence > pending.snapshot.sequenceAtSend ?? 0 else {
                return
            }
            log.warning("Record \(sequence) was skipped, and could be that of the temp basal whose command went unanswered")
            state.skippedRecordSequences.append(sequence)
        }
    }

    private func mayHaveSkippedRecord(of pending: UnfinalizedDose) -> Bool {
        let sequenceAtSend = pending.snapshot.sequenceAtSend ?? 0
        return state.skippedRecordSequences.contains { $0 > sequenceAtSend }
    }
}
