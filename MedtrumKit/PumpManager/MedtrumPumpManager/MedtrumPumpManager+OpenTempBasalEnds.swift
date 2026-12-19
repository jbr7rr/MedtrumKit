import LoopKit

public extension MedtrumPumpManager {
    // MARK: - Temp basals ended back to back

    internal var openTempBasalEnds: [UnfinalizedDose] {
        state.awaitingRecord.filter { dose in
            let ended = dose.snapshot
            return dose.type == .tempBasal && ended.endedOpen && !ended.isFinalized
        }.sorted { $0.startDate < $1.startDate }
    }

    internal var hasOpenTempBasalEnds: Bool {
        doseReportLock.withLock { !openTempBasalEnds.isEmpty }
    }

    internal func awaitsItsReadAfterTheCommand(_ ended: UnfinalizedDose.State, at checkedAt: Date) -> Bool {
        guard ended.endedOpen, !ended.isFinalized, let finishedAt = ended.finishedAt else {
            return false
        }
        let age = checkedAt.timeIntervalSince(finishedAt)
        return age >= 0 && age < openTempBasalEndReadDelay
    }

    /// How long a temp basal ended open waits for its records at most, read or not: its final is not put off further
    internal static let openTempBasalEndMaximumWait: TimeInterval = awaitingRecordTimeout

    internal func endOpen(_ dose: UnfinalizedDose, at endedAt: Date, patchEnd: Date?, lastRecord: Int?) {
        guard dose.endOpen(at: endedAt, patchEnd: patchEnd, endRecord: lastRecord, at: now()) else {
            return
        }
        state.mutateAwaitingRecord { doses in
            guard !doses.contains(where: { $0 === dose }) else {
                return
            }
            doses.append(dose)
        }

        log.info(
            "Temp basal of \(dose.startDate) ended at \(endedAt), where the next one started: reported ended and mutable until " +
                "its records up to \(lastRecord.map { "#\($0)" } ?? "-") are read"
        )
    }

    private static func isReadable(_ ended: UnfinalizedDose.State) -> Bool {
        !ended.recordMatchDisabled && ended.pumpStartTime != nil && ended.patchEndTime != nil && ended.endRecord != nil
    }

    internal func openTempBasalParts(
        of dose: UnfinalizedDose,
        in records: [GetRecordResponse] = [],
        logging: Bool = false
    ) -> (delivered: Double, duration: TimeInterval, sequences: [Int], end: Date)? {
        let ended = dose.snapshot
        guard Self.isReadable(ended), let patchEnd = ended.patchEndTime else {
            return nil
        }
        guard let parts = tempBasalParts(of: dose, in: records, endingAt: patchEnd, through: ended.endRecord, logging: logging),
              abs(parts.end.timeIntervalSince(patchEnd)) <= RecordSyncer.tempBasalStartTolerance
        else {
            return nil
        }
        return parts
    }

    internal func finalizeOpen(
        _ dose: UnfinalizedDose,
        from parts: (delivered: Double, duration: TimeInterval, sequences: [Int], end: Date)
    ) -> NewPumpEvent? {
        let ended = dose.snapshot
        log.info(
            "Record(s) \(parts.sequences.map(String.init).joined(separator: ", ")) finalize the temp basal of " +
                "\(dose.startDate) that ended back to back: \(String(format: "%.1f", parts.duration / 60)) min on the patch, " +
                "delivered \(parts.delivered) U by its records - ended at \(ended.observedEndDate.map { "\($0)" } ?? "-"), " +
                "where the next one started"
        )

        let recorded = dose.startDate.addingTimeInterval(parts.duration)
        if let next = ended.observedEndDate, parts.duration >= Self.shortestComputedDuration, !ended.firstSegmentUncertain,
           next.timeIntervalSince(recorded) > Self.openRecordShortfallTolerance
        {
            log.warning(
                "The records of the temp basal of \(dose.startDate) end \(Int(next.timeIntervalSince(recorded))) s before the " +
                    "next one started: the patch had stopped it - it ends at \(recorded), the schedule after it"
            )
            return finalize(dose, deliveredUnits: parts.delivered, endDate: recorded, .byRecord)
        }
        return finalize(dose, deliveredUnits: parts.delivered, .byRecord)
    }

    /// How much sooner than the next one's start the records of a temp basal ended back to back may end, and it still
    /// have run up to the cancel: the cancel's answer (2 to 4 s on a slow link), the hand-over of the state before the set
    /// (3 s at most as a rule), the set's round trip (4 to 9 s, one record's worth), and a second of each clock's
    /// rounding. A host slower to take the state (up to `dosingHandOverTimeout`) can take it past: the temp basal then
    /// ends where its records do, the schedule after it - as the patch ran it, waiting for the set.
    internal static let openRecordShortfallTolerance: TimeInterval = 20

    internal func settleOpenTempBasalEnds(readThrough: Int? = nil) -> [NewPumpEvent] {
        let readUpTo = max(state.syncedSequenceNumber, readThrough ?? 0)
        let checkedAt = now()
        var events: [NewPumpEvent] = []

        for dose in openTempBasalEnds {
            if let parts = openTempBasalParts(of: dose) {
                if let final = finalizeOpen(dose, from: parts) {
                    events.append(final)
                }
                continue
            }

            let ended = dose.snapshot
            let reason: String
            if !Self.isReadable(ended) {
                if ended.recordMatchDisabled {
                    reason = "its records do not start where its patch start says"
                } else if ended.pumpStartTime == nil {
                    reason = "its patch start is not known, its records can't be told"
                } else {
                    reason = "no record of its end is known"
                }
            } else if let endRecord = ended.endRecord, endRecord <= readUpTo {
                _ = openTempBasalParts(of: dose, logging: true)
                reason = "its records up to \(endRecord) were read, and do not add up to it"
            } else if let finishedAt = ended.finishedAt,
                      checkedAt.timeIntervalSince(finishedAt) >= Self.openTempBasalEndMaximumWait
            {
                reason = "its records were not read within \(Int(Self.openTempBasalEndMaximumWait / 60)) min of its end"
            } else {
                break
            }

            if let pending = state.unconfirmedTempBasal, pending.startDate < dose.startDate, let finishedAt = ended.finishedAt,
               checkedAt.timeIntervalSince(finishedAt) < Self.awaitingRecordMaximumWait
            {
                log.info(
                    "The temp basal of \(dose.startDate) would go final from our estimate, \(reason) - it waits for the one of " +
                        "\(pending.value) U/h whose command went unanswered before it"
                )
                break
            }

            if let final = estimateFinal(dose, because: reason) {
                events.append(final)
            }
        }

        return events
    }

    internal func openTempBasalEndsFromEstimate(because reason: String) -> [NewPumpEvent] {
        openTempBasalEnds.compactMap { estimateFinal($0, because: reason) }
    }

    internal func settleOpenTempBasalEndsRead(through sequence: Int) {
        doseReportLock.withLock {
            let events = settleOpenTempBasalEnds(readThrough: sequence)
            if !events.isEmpty {
                emitPumpEvents(events)
            }
        }
    }

    internal func keepPartOfOpenTempBasal(_ record: BasalRecord, response: GetRecordResponse) -> String? {
        guard RecordSyncer.isSamePatch(response.patchId, state.patchId.toUInt64()) else {
            return nil
        }

        let tolerance = RecordSyncer.tempBasalStartTolerance
        for dose in openTempBasalEnds {
            let ended = dose.snapshot
            guard !ended.recordMatchDisabled, let pumpStartTime = ended.pumpStartTime,
                  RecordSyncer.steps(record.rate) == RecordSyncer.steps(dose.value),
                  ended.endRecord.map({ response.sequence <= $0 }) ?? true
            else {
                continue
            }

            if ended.recordedParts.contains(where: { $0.sequence == response.sequence }) {
                log.info("Record \(response.sequence) is a part of the ended temp basal of \(dose.startDate), kept already")
                return "part of ended temp basal \(dose.startDate)"
            }

            let partStart = ended.recordedParts.last?.end ?? pumpStartTime
            let complete = ended.patchEndTime.map { abs(partStart.timeIntervalSince($0)) <= tolerance && !ended.recordedParts.isEmpty } ?? false
            guard !complete, abs(record.startTime.timeIntervalSince(partStart)) <= tolerance, record.endTime > record.startTime else {
                continue
            }

            let part = UnfinalizedDose.RecordedPart(
                sequence: response.sequence,
                patchId: response.patchId & 0xFFFF,
                start: record.startTime,
                end: record.endTime,
                delivered: record.delivered
            )
            guard dose.keepRecordedPart(part) else {
                continue
            }

            log.info(
                "Record \(response.sequence) is a part of the temp basal of \(dose.startDate) that ended back to back, from " +
                    "\(record.startTime) to \(record.endTime), delivered \(record.delivered) U: kept"
            )

            let events = settleOpenTempBasalEnds(readThrough: response.sequence)
            if !events.isEmpty {
                emitPumpEvents(events)
            }
            return dose.isFinalized ? "finalized temp basal \(dose.startDate)" : "part of ended temp basal \(dose.startDate)"
        }

        return nil
    }

    internal var lastRecordOfOpenTempBasalEnds: Int? {
        doseReportLock.withLock {
            (openTempBasalEnds + [state.unconfirmedTempBasal].compactMap { $0 }).compactMap { $0.snapshot.endRecord }.max()
        }
    }

    internal func readOpenTempBasalEndsSoon(after delay: TimeInterval? = nil) {
        let delay = delay ?? openTempBasalEndReadDelay
        let read = { [weak self] in
            guard let self else {
                return
            }

            let deadline = Date.now.addingTimeInterval(Self.commandActivityTimeout)
            while self.isCommandActive, Date.now < deadline, !self.backgroundReadsStopped.value {
                Thread.sleep(forTimeInterval: 0.2)
            }

            guard !self.backgroundReadsStopped.value, let through = self.lastRecordOfOpenTempBasalEnds else {
                return
            }
            let bolusRuns = self.doseReportLock.withLock { () -> Bool in
                guard self.state.bolusDose != nil else {
                    return false
                }
                self.openTempBasalEndReadAwaitsBolus = true
                return true
            }
            guard !bolusRuns else {
                self.log.info("A bolus is running: the records of the temp basals ended back to back are read once it is over")
                return
            }
            RecordSyncer.syncRecords(pumpManager: self, trigger: .tempBasalEnds, through: through)
        }

        if delay > 0 {
            tempBasalEndQueue.asyncAfter(deadline: .now() + delay, execute: read)
        } else {
            tempBasalEndQueue.async(execute: read)
        }
    }

    internal func stopBackgroundReads() {
        backgroundReadsStopped.value = true
        tempBasalEndQueue.sync {}
    }

    internal func readOpenTempBasalEndsAfterBolus() {
        let due = doseReportLock.withLock { () -> Bool in
            guard openTempBasalEndReadAwaitsBolus, state.bolusDose == nil, pendingTempBasalEndStorage == nil else {
                return false
            }
            openTempBasalEndReadAwaitsBolus = false
            return lastRecordOfOpenTempBasalEnds.map { $0 > state.syncedSequenceNumber } ?? false
        }
        if due {
            readOpenTempBasalEndsSoon(after: 0)
        }
    }
}
