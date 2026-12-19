import Foundation

public extension MedtrumPumpManager {
    internal func adoptRecordSequence(_ sequence: Double, from command: String) {
        let sequence = Int(sequence)

        guard sequence >= state.currentSequenceNumber, state.sessionStartSequence != nil else {
            return
        }

        if sequence > state.currentSequenceNumber {
            log.debug("\(command) wrote record #\(sequence)")
            state.currentSequenceNumber = sequence
        }

        state.sequenceConfirmedAt = now()
        noteRecordSequenceConfirmedInThisRun(at: now(), uptime: uptime())
    }

    internal func noteRecordSequenceConfirmed(receivedAt: Date, receivedUptime: TimeInterval) {
        let confirmedAt = now().addingTimeInterval(receivedAt.timeIntervalSinceNow)
        state.sequenceConfirmedAt = max(state.sequenceConfirmedAt ?? confirmedAt, confirmedAt)
        noteRecordSequenceConfirmedInThisRun(at: confirmedAt, uptime: receivedUptime)
    }

    private func noteRecordSequenceConfirmedInThisRun(at confirmedAt: Date, uptime confirmedUptime: TimeInterval) {
        guard (state.sequenceConfirmedInThisRun?.uptime ?? -.infinity) < confirmedUptime else {
            return
        }
        state.sequenceConfirmedInThisRun = (at: confirmedAt, uptime: confirmedUptime)
    }

    // MARK: - Doses awaiting their record

    /// How long a finished dose waits for its record, once every record the patch has written has been read
    internal static let awaitingRecordTimeout: TimeInterval = .minutes(15)

    /// How long a finished dose waits for its record at most, read up or not
    internal static let awaitingRecordMaximumWait: TimeInterval = .minutes(60)

    /// How far from when its command went out, on the patch clock, the record of a dose whose answer was lost may start
    internal static let recordMatchWindow: TimeInterval = 60

    /// How long before when its answer came - its `sentAt` (`UnfinalizedDose.init(rawValue:)`) - on the patch clock, a
    /// record in the backlog may start to be that of the bolus the released driver had in flight
    /// (`releasedBolusBacklogRecordWindow`). The patch starts delivering before it answers, a second or so (device
    /// 2026-10-14); the rest is an answer late on a slow link.
    internal static let releasedBolusBacklogRecordLead: TimeInterval = 10

    /// How long before when its command went out, on the patch clock, a bolus of ours whose answer was lost may have its
    /// record start - the skew is known to a few seconds (protocol fact C1): a record starting later is never taken for
    /// the bolus the released driver had in flight, which ran before it (`releasedBolusRecordBounds`)
    internal static let lostAnswerBolusRecordLead: TimeInterval = 5

    internal static func isReleasedDriversBolus(_ dose: UnfinalizedDose, _ snapshot: UnfinalizedDose.State? = nil) -> Bool {
        dose.type == .bolus && (snapshot ?? dose.snapshot).sequenceAtSend == nil
    }

    private func recordStart(_ start: Date, mayBeOf dose: UnfinalizedDose, nearItsCommand: Bool) -> Bool {
        let snapshot = dose.snapshot
        if Self.isReleasedDriversBolus(dose, snapshot) {
            return !nearItsCommand && !Self.isBacklogBolus(snapshot)
        }
        guard let sentAt = snapshot.sentAt else {
            return !nearItsCommand
        }
        let offset = start.timeIntervalSince(sentAt.addingTimeInterval(state.patchClockSkew))
        return !nearItsCommand || abs(offset) <= Self.recordMatchWindow
    }

    internal func reconcile(_ response: GetRecordResponse) -> String? {
        switch response.record {
        case let .bolus(record):
            guard record.type == .NORMAL else {
                log.warning("Record \(response.sequence): \(record.type) bolus, we only deliver normal boluses")
                return "not a normal bolus"
            }

            return doseReportLock.withLock { () -> String in
                let waiting = state.awaitingRecord.filter { $0.type == .bolus && !$0.isFinalized }
                let claimed = state.answeredBolusRecords.contains(response.sequence)
                let couldBeOf = { (dose: UnfinalizedDose, nearItsCommand: Bool) -> Bool in
                    let snapshot = dose.snapshot
                    guard !claimed, snapshot.recordSequence == nil, snapshot.sentAt != nil, self.isNumberedOnThisPatch(snapshot)
                    else {
                        return false
                    }
                    return response.sequence > snapshot.sequenceAtSend ?? 0 &&
                        RecordSyncer.steps(record.normalAmount) == RecordSyncer.steps(dose.value) &&
                        self.recordStart(record.startTime, mayBeOf: dose, nearItsCommand: nearItsCommand)
                }
                for dose in unansweredBoluses where couldBeOf(dose, true) {
                    dose.notePossibleRecord(response.sequence)
                }

                let dose: UnfinalizedDose
                if let numbered = waiting.first(where: {
                    $0.recordSequence == response.sequence && isNumberedOnThisPatch($0.snapshot)
                }) {
                    let answeredStart = numbered.snapshot.pumpStartTime
                    let startDiffers = answeredStart.map {
                        abs(record.startTime.timeIntervalSince($0)) > RecordSyncer.bolusStartTolerance
                    } ?? false
                    if startDiffers || RecordSyncer.steps(record.normalAmount) != RecordSyncer.steps(numbered.value) {
                        log.warning(
                            "Record \(response.sequence) of the bolus of \(numbered.startDate) is of \(record.normalAmount) U " +
                                "from \(record.startTime), where we asked for \(numbered.value) U and its answer said " +
                                "\(answeredStart.map { "\($0)" } ?? "-") - finalizing it with it, by its number"
                        )
                    }
                    dose = numbered
                } else if claimed {
                    if let index = state.bolusesFinalWithoutRecord.firstIndex(where: { $0.recordSequence == response.sequence }) {
                        let final = state.bolusesFinalWithoutRecord.remove(at: index)
                        log.info(
                            "Record \(response.sequence) is that of the bolus of \(final.units) U sent at \(final.sentAt), final " +
                                "from our estimate already"
                        )
                        explain(response.sequence, delivered: record.normalDelivered, from: record.startTime, by: final)
                    } else {
                        log.info("Record \(response.sequence) is that of a bolus of ours finalized already, matching nothing")
                    }
                    return "answered bolus finalized already"
                } else if let shifted = waiting.first(where: {
                    isNumberedOnThisPatch($0.snapshot) && isRecordPastItsTakenNumber(record, response.sequence, of: $0)
                }) {
                    if let other = waiting.first(where: { $0 !== shifted && couldBeOf($0, true) }) {
                        log.warning(
                            "Record \(response.sequence) could also be that of the bolus of \(other.startDate) whose answer " +
                                "was lost: taken for the bolus of \(shifted.startDate), whose answered start it has"
                        )
                    }
                    log.info(
                        "Record \(response.sequence) is that of the bolus of \(shifted.startDate), the record its answer named " +
                            "#\(shifted.recordSequence ?? 0) one of another kind: at its answered start, of its amount"
                    )
                    noteAnsweredBolusRecord(response.sequence)
                    dose = shifted
                } else if let released = waiting.first(where: { Self.isReleasedDriversBolus($0) }),
                          let outcome = matchReleasedBolusRecord(PossibleBolusRecord(record, response.sequence), of: released)
                {
                    return outcome
                } else if let unanswered = waiting.first(where: { couldBeOf($0, true) }) {
                    noteAnsweredBolusRecord(response.sequence)
                    dose = unanswered
                } else {
                    log.info(
                        "Record \(response.sequence): bolus of \(record.normalAmount) U at \(record.startTime) " +
                            "matches no dose of ours, not imported"
                    )
                    var possiblyOurs = false
                    for dose in bolusesWithoutTheirAnsweredRecord where couldBeOf(dose, false) {
                        if dose.snapshot.confirmation == .uncertain {
                            dose.notePossibleRecord(response.sequence)
                        }
                        possiblyOurs = true
                    }
                    warnOfBolusNotCounted(PossibleBolusRecord(record, response.sequence), possiblyOurs: possiblyOurs)
                    return "unmatched"
                }

                state.possibleBolusRecords.removeAll { $0.sequence == response.sequence }

                let matched = dose.snapshot
                log.info(
                    "Record \(response.sequence) finalizes the bolus of \(dose.startDate) " +
                        "(\(matched.finishReason?.rawValue ?? "-")): delivered \(record.normalDelivered) U of \(dose.value) U, " +
                        "last reported \(matched.deliveredUnits) U"
                )

                emitFinal(dose, deliveredUnits: record.normalDelivered)
                return "finalized bolus \(dose.startDate)"
            }

        case let .basal(record):
            if record.endReason?.isSuspendedByPump() == true {
                log.info("Record \(response.sequence): \(record.type) segment ended by \(record.endReason.map { "\($0)" } ?? "-")")
            }

            guard record.type.isTempBasal() else {
                return nil
            }

            guard record.type == .ABSOLUTE_TEMP else {
                log.info("Record \(response.sequence): \(record.type) segment, we only set absolute temp basals - not ours")
                return "not an absolute temp basal"
            }

            return doseReportLock.withLock { () -> String in
                if let outcome = keepPartOfOpenTempBasal(record, response: response) {
                    return outcome
                }

                if let dose = state.awaitingRecord.first(where: { dose in
                    guard dose.type == .tempBasal, let pumpStartTime = dose.pumpStartTime else {
                        return false
                    }
                    return abs(record.startTime.timeIntervalSince(pumpStartTime)) <= RecordSyncer.tempBasalStartTolerance
                }) {
                    log.info("Record \(response.sequence) is that of the temp basal of \(dose.startDate), final already")
                    return "temp basal finalized already"
                }

                if let outcome = keepPartOfRunningTempBasal(record, response: response) {
                    return outcome
                }

                if let finalized = finalizeUnconfirmedTempBasal(from: record, sequence: response.sequence) {
                    emitPumpEvents(finalized.events)
                    return finalized.outcome
                }

                log.info(
                    "Record \(response.sequence): temp basal of \(record.rate) U/h at \(record.startTime) matches no " +
                        "dose of ours, not imported"
                )
                return "unmatched"
            }

        case .event,
             .invalid,
             .tdd,
             .truncated,
             .unhandled:
            return nil
        }
    }

    private func warnOfBolusNotCounted(_ unmatched: PossibleBolusRecord, possiblyOurs: Bool) {
        let sequence = unmatched.sequence
        guard !state.unmatchedBolusRecords.contains(sequence) else {
            return
        }
        guard let sessionStart = state.sessionStartSequence else {
            log.info("Record \(sequence): the patch is not taken up yet, no status has named its newest record - not told of")
            return
        }
        guard sequence > sessionStart else {
            log.info("Record \(sequence) was written before the patch was taken up, at #\(sessionStart): not told of")
            return
        }
        state.unmatchedBolusRecords = Array((state.unmatchedBolusRecords + [sequence]).suffix(Self.unmatchedBolusRecordsKept))

        guard !possiblyOurs else {
            log.info(
                "Record \(sequence) could be that of a bolus of ours whose answer was lost, waiting on its record: " +
                    "looked at again as it settles"
            )
            state.possibleBolusRecords = Array((state.possibleBolusRecords + [unmatched]).suffix(Self.unmatchedBolusRecordsKept))
            return
        }
        tellOfBolusRecord(unmatched)
    }

    private func matchReleasedBolusRecord(_ read: PossibleBolusRecord, of dose: UnfinalizedDose) -> String? {
        guard let sessionStart = state.sessionStartSequence,
              RecordSyncer.steps(read.amount) == RecordSyncer.steps(dose.value)
        else {
            return nil
        }

        let snapshot = dose.snapshot
        if read.sequence > sessionStart {
            guard !Self.isBacklogBolus(snapshot) else {
                return nil
            }
            guard releasedBolusRecordBounds(units: dose.value, sentAt: snapshot.sentAt ?? dose.startDate).contains(read.startTime)
            else {
                log.info(
                    "Record \(read.sequence), past the session start #\(sessionStart) and of its amount, starts too far from " +
                        "when the bolus of \(dose.startDate) the released driver had in flight went out to be its own"
                )
                return nil
            }
            let skew = state.patchClockSkew
            let othersWaiting = ([state.bolusDose].compactMap { $0 } + state.awaitingRecord).filter { other in
                other !== dose && other.type == .bolus && !other.isFinalized
            }
            if let later = othersWaiting.first(where: { other in
                let snapshot = other.snapshot
                guard snapshot.recordSequence == nil, !Self.isReleasedDriversBolus(other, snapshot),
                      let sentAt = snapshot.sentAt
                else {
                    return false
                }
                return read.startTime >= sentAt.addingTimeInterval(skew - Self.lostAnswerBolusRecordLead)
            }) {
                log.info(
                    "Record \(read.sequence) starts after the bolus of \(later.startDate), whose answer was lost, went out: " +
                        "not that of the bolus of \(dose.startDate) the released driver had in flight, which ran before it"
                )
                return nil
            }
            if !othersWaiting.isEmpty {
                log.info(
                    "Record \(read.sequence) is taken for the bolus of \(dose.startDate) the released driver had in flight " +
                        "while the bolus(es) of \(othersWaiting.map { "\($0.startDate)" }.joined(separator: ", ")) of this build " +
                        "wait on theirs"
                )
            }
            log.info(
                "Record \(read.sequence), past the session start #\(sessionStart) and of its amount, is that of the bolus of " +
                    "\(dose.startDate) the released driver had in flight: nothing else ran"
            )
            takeReleasedBolusRecord(read, for: dose)
            return "finalized bolus \(dose.startDate)"
        }

        guard Self.isBacklogBolus(snapshot),
              releasedBolusBacklogRecordWindow(of: dose, snapshot).contains(read.startTime),
              read.sequence >= state.releasedBolusBacklogRecord?.sequence ?? read.sequence
        else {
            return nil
        }
        if let kept = state.releasedBolusBacklogRecord, kept.sequence != read.sequence {
            log.info("Record \(read.sequence), newer than record \(kept.sequence), is kept for the bolus of \(dose.startDate) instead")
        }
        state.releasedBolusBacklogRecord = read

        guard mayTakeReleasedBolusBacklogRecord(of: dose, readThrough: max(state.syncedSequenceNumber, read.sequence)) else {
            log.info(
                "Record \(read.sequence) could be that of the bolus of \(dose.startDate) the released driver had in flight: " +
                    "kept until every record written since it ended is read, a newer one may follow"
            )
            return "kept for bolus \(dose.startDate)"
        }
        takeReleasedBolusRecord(read, for: dose)
        return "finalized bolus \(dose.startDate)"
    }

    private func releasedBolusRecordBounds(units: Double, sentAt: Date) -> ClosedRange<Date> {
        let skew = state.patchClockSkew
        return sentAt.addingTimeInterval(skew - Self.recordMatchWindow) ...
            UnfinalizedDose.deliveryDeadline(of: units, sentAt: sentAt).addingTimeInterval(skew)
    }

    private static func isBacklogBolus(_ snapshot: UnfinalizedDose.State) -> Bool {
        snapshot.finishReason == .completionNotSeen && snapshot.lastProgressAt == nil
    }

    private func releasedBolusBacklogRecordWindow(of dose: UnfinalizedDose, _ snapshot: UnfinalizedDose.State) -> ClosedRange<Date> {
        let skew = state.patchClockSkew
        let answeredAt = (snapshot.sentAt ?? dose.startDate).addingTimeInterval(skew)
        return answeredAt.addingTimeInterval(-Self.releasedBolusBacklogRecordLead) ...
            dose.deliveryDeadline(of: snapshot).addingTimeInterval(skew)
    }

    private func mayTakeReleasedBolusBacklogRecord(of dose: UnfinalizedDose, readThrough: Int) -> Bool {
        isCaughtUp(after: dose.deliveryDeadline(of: dose.snapshot), readThrough: readThrough)
    }

    private func takeReleasedBolusRecord(_ record: PossibleBolusRecord, for dose: UnfinalizedDose) {
        noteAnsweredBolusRecord(record.sequence)
        state.possibleBolusRecords.removeAll { $0.sequence == record.sequence }

        let matched = dose.snapshot
        log.info(
            "Record \(record.sequence) finalizes the bolus of \(dose.startDate) the released driver had in flight " +
                "(\(matched.finishReason?.rawValue ?? "-")): delivered \(record.delivered) U of \(dose.value) U, last " +
                "reported \(matched.deliveredUnits) U"
        )
        emitFinal(dose, deliveredUnits: record.delivered)
    }

    internal func settleReleasedBolusBacklogRecord() {
        doseReportLock.withLock {
            guard let kept = state.releasedBolusBacklogRecord,
                  let dose = state.awaitingRecord.first(where: { !$0.isFinalized && Self.isReleasedDriversBolus($0) }),
                  mayTakeReleasedBolusBacklogRecord(of: dose, readThrough: state.syncedSequenceNumber)
            else {
                return
            }
            takeReleasedBolusRecord(kept, for: dose)
        }
    }

    private func tellOfBolusRecord(_ unmatched: PossibleBolusRecord) {
        let skew = state.patchClockSkew
        if let index = state.bolusesFinalWithoutRecord.firstIndex(where: { final in
            if let recordSequence = final.recordSequence, recordSequence == unmatched.sequence {
                return true
            }
            guard RecordSyncer.steps(unmatched.amount) == RecordSyncer.steps(final.units),
                  RecordSyncer.steps(unmatched.delivered) <= RecordSyncer.steps(final.units)
            else {
                return false
            }
            if let pumpStartTime = final.pumpStartTime {
                return abs(unmatched.startTime.timeIntervalSince(pumpStartTime)) <= RecordSyncer.bolusStartTolerance
            }
            guard !final.datedByItsAnswer else {
                return releasedBolusRecordBounds(units: final.units, sentAt: final.sentAt).contains(unmatched.startTime)
            }
            return abs(unmatched.startTime.timeIntervalSince(final.sentAt.addingTimeInterval(skew))) <= Self.recordMatchWindow
        }) {
            let final = state.bolusesFinalWithoutRecord.remove(at: index)
            log.info(
                "Record \(unmatched.sequence) is that of the bolus of \(final.units) U sent at \(final.sentAt), final from our " +
                    "estimate already"
            )
            explain(unmatched.sequence, delivered: unmatched.delivered, from: unmatched.startTime, by: final)
            return
        }

        tellOfBolusNotCounted(unmatched)
    }

    private func explain(_ sequence: Int, delivered: Double, from startTime: Date, by final: BolusFinalWithoutRecord) {
        if let taken = final.taken, RecordSyncer.steps(taken.delivered) == RecordSyncer.steps(delivered) {
            log.info(
                "Record \(sequence): \(delivered) U delivered, as record \(taken.sequence) taken for it - compared as that one " +
                    "was taken"
            )
        } else {
            compare(final.delivered, withItsRecord: delivered, from: startTime, sequence)
        }
        guard let taken = final.taken else {
            return
        }
        log.warning(
            "Record \(taken.sequence), taken for that of the bolus sent at \(final.sentAt) as it went final, is another " +
                "bolus's: its own is \(sequence)"
        )
        tellOfBolusNotCounted(taken)
    }

    private func tellOfBolusNotCounted(_ unmatched: PossibleBolusRecord) {
        let skew = state.patchClockSkew
        guard RecordSyncer.steps(unmatched.delivered) > 0 else {
            log.info("Record \(unmatched.sequence) delivered nothing: not told of")
            return
        }
        let startedAt = unmatched.startTime.addingTimeInterval(-skew)
        log.warning(
            "Record \(unmatched.sequence): a bolus of \(unmatched.delivered) U delivered from \(startedAt) that the host has " +
                "no dose of - the user is told to add it"
        )
        emitAlert(alertType: .bolusNotCounted(units: unmatched.delivered, at: startedAt))
    }

    private func compare(_ counted: Double, withItsRecord delivered: Double, from startTime: Date, _ sequence: Int) {
        let apart = RecordSyncer.steps(delivered) - RecordSyncer.steps(counted)
        guard abs(apart) > 1 else {
            log.info("Record \(sequence): \(delivered) U delivered, \(counted) U counted - not told of")
            return
        }
        let startedAt = startTime.addingTimeInterval(-state.patchClockSkew)
        log.warning(
            "Record \(sequence): the bolus of \(startedAt) delivered \(delivered) U, the host has \(counted) U from our " +
                "estimate - " + (apart > 0 ? "the user is told to add the rest" : "insulin on board overstated, the user is told")
        )
        emitAlert(alertType: .bolusMiscounted(counted: counted, delivered: delivered, at: startedAt))
    }

    internal func settlePossibleBolusRecords(
        after dose: UnfinalizedDose,
        _ outcome: UncertainDelivery.Outcome
    ) -> PossibleBolusRecord? {
        guard !state.possibleBolusRecords.isEmpty else {
            return nil
        }
        let couldBe = { (possible: PossibleBolusRecord, dose: UnfinalizedDose) -> Bool in
            let snapshot = dose.snapshot
            return dose.type == .bolus && snapshot.recordSequence == nil && self.isNumberedOnThisPatch(snapshot) &&
                possible.sequence > snapshot.sequenceAtSend ?? 0 &&
                RecordSyncer.steps(possible.amount) == RecordSyncer.steps(dose.value) &&
                self.recordStart(possible.startTime, mayBeOf: dose, nearItsCommand: false)
        }

        let final = dose.snapshot
        var taken: PossibleBolusRecord?
        var kept: [PossibleBolusRecord] = []
        for possible in state.possibleBolusRecords {
            if taken == nil, outcome == .byEstimate, couldBe(possible, dose) {
                taken = possible
                log.info(
                    "Record \(possible.sequence), possibly that of the bolus of \(dose.startDate) whose answer was lost, " +
                        "final from our estimate: taken for its record"
                )
                compare(final.finalDeliveredUnits ?? dose.value, withItsRecord: possible.delivered, from: possible.startTime, possible.sequence)
            } else if bolusesWithoutTheirAnsweredRecord.contains(where: { $0 !== dose && couldBe(possible, $0) }) {
                kept.append(possible)
            } else {
                log.info("Record \(possible.sequence) is no bolus of ours that waits on its record after all")
                tellOfBolusRecord(possible)
            }
        }
        state.possibleBolusRecords = kept
        return taken
    }

    /// The unmatched bolus records looked at, and those possibly ours, kept: a patch session's worth, and some
    private static let unmatchedBolusRecordsKept = 50

    internal func noteAnsweredBolusRecordTaken(by response: GetRecordResponse) {
        switch response.record {
        case .basal,
             .event,
             .tdd,
             .unhandled:
            break
        case .bolus,
             .invalid,
             .truncated:
            return
        }
        doseReportLock.withLock {
            for dose in state.awaitingRecord + [state.bolusDose].compactMap({ $0 })
                where dose.type == .bolus && dose.recordSequence == response.sequence
            {
                guard dose.noteAnsweredRecordTaken() else {
                    continue
                }
                log.warning(
                    "Record \(response.sequence), the one the answer to the bolus of \(dose.startDate) named, is no bolus " +
                        "record: the bolus's own is numbered after it, matched by its answered start"
                )
            }
        }
    }

    private func isRecordPastItsTakenNumber(_ record: BolusRecord, _ sequence: Int, of dose: UnfinalizedDose) -> Bool {
        let snapshot = dose.snapshot
        guard snapshot.answeredRecordTaken, let answered = snapshot.recordSequence, sequence > answered,
              let answeredStart = snapshot.pumpStartTime
        else {
            return false
        }
        return abs(record.startTime.timeIntervalSince(answeredStart)) <= RecordSyncer.bolusStartTolerance &&
            RecordSyncer.steps(record.normalAmount) == RecordSyncer.steps(dose.value) &&
            RecordSyncer.steps(record.normalDelivered) <= RecordSyncer.steps(dose.value)
    }
}

extension PossibleBolusRecord {
    init(_ record: BolusRecord, _ sequence: Int) {
        self.init(sequence: sequence, amount: record.normalAmount, delivered: record.normalDelivered, startTime: record.startTime)
    }
}
