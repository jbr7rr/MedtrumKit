import LoopKit

public extension MedtrumPumpManager {
    internal func updateBolusProgress(delivered: Double, fullSync: Bool, receivedAt: Date, receivedUptime: TimeInterval) {
        let outcome = doseReportLock.withLock { () -> (dose: UnfinalizedDose, confirmed: Bool)? in
            guard let doseEntry = state.bolusDose else {
                return nil
            }

            let running = doseEntry.snapshot
            guard !running.isFinished,
                  !Self.statusPredatesCommand(of: running, receivedAt: receivedAt, receivedUptime: receivedUptime),
                  !(fullSync && running.confirmation == .uncertain)
            else {
                return nil
            }

            let progress = doseEntry.updateProgress(delivered: delivered, at: receivedAt, uptime: receivedUptime)
            return progress.taken ? (doseEntry, progress.confirmed) : nil
        }

        if let outcome, outcome.confirmed {
            log.info("The patch reports delivering the bolus of \(outcome.dose.startDate) whose command went unanswered: confirmed")
        }
    }

    @discardableResult internal func completeBolus(
        delivered: Double,
        receivedAt: Date,
        receivedUptime: TimeInterval,
        endedAt: Date? = nil
    ) -> Bool {
        let completed = doseReportLock.withLock { () -> Bool in
            guard let doseEntry = state.bolusDose else {
                return false
            }

            let running = doseEntry.snapshot
            guard !running.isFinished,
                  !Self.statusPredatesCommand(of: running, receivedAt: receivedAt, receivedUptime: receivedUptime)
            else {
                return false
            }

            if running.confirmation == .uncertain {
                log.info("The patch reports completing the bolus of \(doseEntry.startDate) whose command went unanswered")
            }

            var events = runningTempBasal()
            events.append(contentsOf: awaitRecord(doseEntry, .completed, deliveredUnits: delivered, endedAt: endedAt ?? Date.now))
            endBolusStallWatch(
                doseEntry,
                delivered: doseEntry.deliveredUnits,
                receivedAt: receivedAt,
                receivedUptime: receivedUptime,
                "completed"
            )
            state.bolusDose = nil
            state.lastSync = Date.now
            emitBolusEvents(events)
            return true
        }

        guard completed else {
            return false
        }

        notifyStateDidChange()

        pumpDelegate.notify { delegate in
            guard let delegate = delegate else {
                return
            }

            delegate.pumpManager(
                self,
                didReadReservoirValue: self.state.reservoir.rounded(toPlaces: 1),
                at: self.state.lastSync
            ) { result in
                switch result {
                case let .failure(error):
                    self.handlePumpDelegateError(method: "didReadReservoirValue", error)
                case .success:
                    break
                }
            }
        }

        return true
    }

    internal struct EarlyBolusCompletion {
        let delivered: Double
        let record: Int?
        let receivedAt: Date
        let receivedUptime: TimeInterval
    }

    internal func noteCompletionWithNoBolusRunning(delivered: Double, record: Int?, receivedAt: Date, receivedUptime: TimeInterval) {
        let registeredSince = doseReportLock.withLock { () -> Bool in
            guard state.bolusDose == nil else {
                return true
            }

            if let pending = state.pendingBolus, isCompletion(record: record, of: pending) {
                log.info(
                    "Completion of \(delivered) U, record \(record.map { "#\($0)" } ?? "-"), before the answer to the " +
                        "bolus of \(pending.units) U sent at \(pending.sentAt): kept for it"
                )
                earlyBolusCompletion = EarlyBolusCompletion(
                    delivered: delivered,
                    record: record,
                    receivedAt: receivedAt,
                    receivedUptime: receivedUptime
                )
                return false
            }

            raiseCancelledBolus(delivered: delivered, record: record)
            return false
        }

        if registeredSince, !completeBolus(delivered: delivered, receivedAt: receivedAt, receivedUptime: receivedUptime) {
            raiseCancelledBolus(delivered: delivered, record: record)
        }
    }

    private func isCompletion(record: Int?, of pending: PendingBolus) -> Bool {
        let cancelled = recentlyCancelledBolus()
        guard let record else {
            return cancelled == nil
        }
        return record > pending.sequenceAtSend && (cancelled.map { $0.snapshot.recordSequence != nil } ?? true)
    }

    @discardableResult internal func completeBolusEarly(_ dose: UnfinalizedDose, _ early: EarlyBolusCompletion) -> Bool {
        guard !dose.snapshot.isFinished else {
            return true
        }

        var notIts: String?
        if let record = early.record, let answered = dose.snapshot.recordSequence, record != answered {
            notIts = "it names record #\(record), the bolus is #\(answered)"
        } else if RecordSyncer.steps(early.delivered) > RecordSyncer.steps(dose.value) {
            notIts = "the bolus was for \(dose.value) U"
        } else if !completeBolus(
            delivered: early.delivered,
            receivedAt: early.receivedAt,
            receivedUptime: early.receivedUptime,
            endedAt: early.receivedAt
        ) {
            notIts = "it came before the bolus went out"
        }

        guard let notIts else {
            log.info("The bolus of \(dose.startDate) completed before its answer came: \(early.delivered) U")
            return true
        }

        log.warning("The completion of \(early.delivered) U before the answer is not the bolus of \(dose.startDate)'s: \(notIts)")
        raiseCancelledBolus(delivered: early.delivered, record: early.record)
        return false
    }

    private func recentlyCancelledBolus() -> UnfinalizedDose? {
        let cutoff = Date.now.addingTimeInterval(-Self.cancelledBolusCompletionWindow)
        return state.awaitingRecord.last(where: { dose in
            let snapshot = dose.snapshot
            return dose.type == .bolus && snapshot.finishReason == .cancelled && !snapshot.isFinalized &&
                (snapshot.finishedAt ?? .distantPast) > cutoff
        })
    }

    internal func raiseCancelledBolus(delivered: Double, record: Int? = nil) {
        doseReportLock.withLock {
            guard let cancelled = recentlyCancelledBolus() else {
                return
            }

            let ended = cancelled.snapshot
            let kept = ended.deliveredUnits
            let isItsOwn = ended.confirmation == .uncertain && state.pendingBolus == nil && isNumberedOnThisPatch(ended) &&
                record.map { record in
                    record > ended.sequenceAtSend ?? .max && !state.answeredBolusRecords.contains(record)
                } == true
            let changed = isItsOwn ? cancelled.confirmAfterEnd(delivered: delivered) : cancelled.raiseAfterEnd(to: delivered)
            log.info(
                "Completion of \(delivered) U after the cancel of the bolus of \(cancelled.startDate), record " +
                    "\(ended.recordSequence.map { "#\($0)" } ?? "-"): " +
                    (cancelled.deliveredUnits > kept ? "raising its amount from \(kept) U" : "keeping its \(kept) U") +
                    (isItsOwn ? " - it names #\(record ?? 0), its own: its command unanswered, counted as that, not in " +
                        "full, until its record" : "")
            )
            guard changed else {
                return
            }
            emitPumpEvents([], unlessTempBasalEndPending: true)
        }
    }

    /// The completion the patch sends after a cancel comes within a second or so
    private static let cancelledBolusCompletionWindow: TimeInterval = .minutes(2)

    @discardableResult internal func completeBolusByItsRecord(
        delivered: Double,
        newestRecord: Int,
        receivedAt: Date,
        receivedUptime: TimeInterval
    ) -> Bool {
        let completed = doseReportLock.withLock { () -> Bool in
            guard let doseEntry = state.bolusDose else {
                return false
            }

            let running = doseEntry.snapshot
            guard !running.isFinished, let recordSequence = running.recordSequence, newestRecord >= recordSequence,
                  !Self.statusPredatesCommand(of: running, receivedAt: receivedAt, receivedUptime: receivedUptime)
            else {
                return false
            }

            guard RecordSyncer.steps(delivered) <= RecordSyncer.steps(doseEntry.value) else {
                log.warning(
                    "A full status names record #\(newestRecord), past the bolus of \(doseEntry.startDate)'s #\(recordSequence), " +
                        "and a bolus of \(delivered) U completed - more than it was for: left to its deadline"
                )
                return false
            }

            log.warning(
                "A full status names record #\(newestRecord): the bolus of \(doseEntry.startDate), #\(recordSequence), is " +
                    "over, its completion not seen - \(delivered) U, as the status says, until its record"
            )
            var events = runningTempBasal()
            events.append(contentsOf: awaitRecord(doseEntry, .completed, deliveredUnits: delivered, endedAt: nil))
            endBolusStallWatch(
                doseEntry,
                delivered: doseEntry.deliveredUnits,
                receivedAt: receivedAt,
                receivedUptime: receivedUptime,
                "its completion not seen, its record written"
            )
            state.bolusDose = nil
            state.lastSync = Date.now
            emitBolusEvents(events)
            return true
        }

        if completed {
            notifyStateDidChange()
        }
        return completed
    }

    internal func checkBolusDone(receivedAt: Date, receivedUptime: TimeInterval) {
        let ended = doseReportLock.withLock { () -> UnfinalizedDose.State? in
            guard let doseEntry = state.bolusDose else {
                return nil
            }

            let running = doseEntry.snapshot
            guard !running.isFinished, now() >= doseEntry.deliveryDeadline(of: running),
                  !Self.statusPredatesCommand(of: running, receivedAt: receivedAt, receivedUptime: receivedUptime)
            else {
                return nil
            }

            var events = runningTempBasal()
            events.append(contentsOf: awaitRecord(doseEntry, .completionNotSeen, endedAt: nil))
            endBolusStallWatch(
                doseEntry,
                delivered: doseEntry.deliveredUnits,
                receivedAt: receivedAt,
                receivedUptime: receivedUptime,
                "past its deadline",
                endSeen: false
            )
            if !Self.isReleasedDriversBolus(doseEntry, running) {
                noteUncertainDelivery(.bolus, .endNotSeen, of: doseEntry)
            }
            state.bolusDose = nil
            state.lastSync = Date.now
            emitBolusEvents(events)
            return running
        }

        guard let ended else {
            return
        }

        if ended.sequenceAtSend == nil {
            log.warning(
                "The bolus the released driver had in flight ended unseen, last reported \(ended.deliveredUnits) U: counted " +
                    "in full until its record says otherwise - uncertain only if it is not found"
            )
            notifyStateDidChange()
            return
        } else if ended.confirmation == .uncertain {
            log.warning(
                "The bolus whose command went unanswered is past its deadline, last reported \(ended.deliveredUnits) U: " +
                    "counted in full until its record says otherwise"
            )
        } else {
            log.warning("Bolus ended unseen... last reported \(ended.deliveredUnits) U, counted in full until its record")
        }

        notifyStateDidChange()

        guard ended.confirmation == .confirmed else {
            return
        }

        pumpDelegate.notify { delegate in
            guard let delegate = delegate else {
                self.log.warning("No pump delegate, not notifying...")
                return
            }

            delegate.pumpManager(self, didError: .uncertainDelivery)
        }
    }

    internal func warnOfUncertainBolus(_ dose: UnfinalizedDose) {
        pumpDelegate.notify { delegate in
            guard let delegate = delegate else {
                self.log.warning("No pump delegate, not notifying...")
                return
            }

            guard dose.noteUncertaintyReported() else {
                return
            }

            delegate.pumpManager(self, didError: .uncertainDelivery)
            self.notifyStateDidChange()
        }
    }

    internal func takeOverPendingBolus() {
        doseReportLock.withLock {
            if let pending = state.pendingBolus {
                state.pendingBolus = nil

                let registered = ([state.bolusDose].compactMap { $0 } + state.awaitingRecord).contains { dose in
                    dose.type == .bolus && dose.sentAt == pending.sentAt
                }
                if registered {
                    log.info("The bolus of \(pending.units) U sent at \(pending.sentAt) was registered already")
                } else if let running = state.bolusDose {
                    log.error(
                        "The bolus of \(pending.units) U sent at \(pending.sentAt) is pending, with the bolus of " +
                            "\(running.startDate) running - keeping that one"
                    )
                } else {
                    let dose = UnfinalizedDose(
                        units: pending.units,
                        duration: estimatedDuration(toBolus: pending.units),
                        activationType: pending.automatic ? .automatic : .manualNoRecommendation,
                        insulinType: state.insulinType,
                        confirmation: .uncertain,
                        startDate: pending.sentAt
                    )
                    dose.noteCommand(
                        sentAt: pending.sentAt,
                        uptime: nil,
                        sequence: pending.sequenceAtSend,
                        patchId: pending.sequencePatchId
                    )

                    if state.patchSessionEnded {
                        log.error(
                            "The app stopped while the bolus of \(pending.units) U sent at \(pending.sentAt) awaited its " +
                                "answer, as the patch session ended: sent to the old patch, it is final in full"
                        )
                        _ = finalizeBolusOfEndedSession(dose, unanswered: true)
                    } else {
                        if let answered = state.answeredBolusRecords.last(where: { $0 > pending.sequenceAtSend }) {
                            dose.noteAnswer(recordSequence: answered)
                            log.info("The bolus of \(pending.units) U sent at \(pending.sentAt) was answered as record #\(answered)")
                        }

                        state.bolusDose = dose
                        noteUncertainDelivery(.bolus, .appRestarted, of: dose)
                        log.error(
                            "The app stopped while the bolus of \(pending.units) U sent at \(pending.sentAt) awaited its " +
                                "answer, or before the host took the state for it to be written: it may be delivering. " +
                                "Counted in full until the patch shows it, or its record says otherwise - not sent again"
                        )
                    }
                }
            }

            if state.patchSessionEnded {
                _ = finalizeBolusesLeftByTheEndedSession()
            }

            if let bolus = state.bolusDose {
                let running = bolus.snapshot
                if running.confirmation == .uncertain, !running.isFinished, !running.uncertaintyReported {
                    bolusFromLastRun = bolus
                }
            }
        }
    }

    internal func reportBolusFromLastRun() {
        guard pumpDelegate.delegate != nil else {
            return
        }

        doseReportLock.withLock {
            let counted = bolusesCountedAtSessionEndUntold
            guard !counted.isEmpty else {
                return
            }
            emitPumpEvents([], replacePendingEvents: false, unlessTempBasalEndPending: true)
            for dose in counted {
                warnOfBolusCountedAtSessionEnd(dose)
            }
        }

        let dose = doseReportLock.withLock { () -> UnfinalizedDose? in
            guard let dose = bolusFromLastRun else {
                return nil
            }
            bolusFromLastRun = nil

            let running = dose.snapshot
            if state.bolusDose === dose, !running.isFinished {
                emitPumpEvents([NewPumpEvent.bolus(dose: dose.doseEntry(of: running, isMutable: true))], replacePendingEvents: false)
            }
            noteUncertainDelivery(.bolus, .unanswered, of: dose)
            return dose
        }

        guard let dose else {
            return
        }

        notifyStateDidChange()
        warnOfUncertainBolus(dose)
    }

    internal var bolusesCountedAtSessionEndUntold: [UnfinalizedDose] {
        state.awaitingRecord.filter { $0.type == .bolus && $0.isFinalized && $0.snapshot.sessionEndAlertPending }
    }

    internal func finalizeInterruptedBolus(countsInFull: Bool = false) -> [NewPumpEvent] {
        guard let doseEntry = state.bolusDose else {
            return []
        }

        log.warning(
            "Patch session ended during a bolus... \(doseEntry.deliveredUnits) U of the \(doseEntry.value) U" +
                (countsInFull ? " - forced: its patch may deliver it still, it is final in full" : "")
        )

        endBolusStallWatch(
            doseEntry,
            delivered: doseEntry.deliveredUnits,
            receivedAt: now(),
            receivedUptime: uptime(),
            "its patch session ended",
            endSeen: false
        )
        state.bolusDose = nil

        if countsInFull {
            guard let event = finalizeInFullAtSessionEnd(doseEntry) else {
                return []
            }
            warnOfBolusCountedAtSessionEnd(doseEntry)
            return [event]
        }

        guard doseEntry.finish(.interrupted, endedAt: nil, at: now()) else {
            return []
        }
        noteUncertainDelivery(.bolus, .patchDeactivated, of: doseEntry)
        guard let event = finalize(doseEntry, deliveredUnits: nil, .byEstimate) else {
            return []
        }

        if doseEntry.confirmation == .confirmed {
            pumpDelegate.notify { delegate in
                guard let delegate = delegate else {
                    self.log.warning("No pump delegate, not notifying...")
                    return
                }

                delegate.pumpManager(self, didError: .uncertainDelivery)
            }
        }

        return [event]
    }
}
