import LoopKit

public extension MedtrumPumpManager {
    internal func keepPartOfRunningTempBasal(_ record: BasalRecord, response: GetRecordResponse) -> String? {
        let dose = state.basalDose
        let running = dose.snapshot
        let tolerance = RecordSyncer.tempBasalStartTolerance
        guard dose.type == .tempBasal, !running.isFinished, !running.recordMatchDisabled,
              let pumpStartTime = running.pumpStartTime,
              RecordSyncer.isSamePatch(response.patchId, state.patchId.toUInt64()),
              RecordSyncer.steps(record.rate) == RecordSyncer.steps(dose.value)
        else {
            return nil
        }

        if running.recordedParts.contains(where: { $0.sequence == response.sequence }) {
            log.info("Record \(response.sequence) is a part of the running temp basal of \(dose.startDate), kept already")
            return "part of running temp basal \(dose.startDate)"
        }

        let partStart = running.recordedParts.last?.end ?? pumpStartTime
        guard abs(record.startTime.timeIntervalSince(partStart)) <= tolerance, record.endTime > record.startTime else {
            return nil
        }

        let utcOffset = state.patchUTCOffset ?? TimeInterval(TimeZone.current.secondsFromGMT())
        let part = UnfinalizedDose.RecordedPart(
            sequence: response.sequence,
            patchId: response.patchId & 0xFFFF,
            start: record.startTime,
            end: record.endTime,
            delivered: record.delivered
        )
        guard dose.keepRecordedPart(part) else {
            return nil
        }

        log.info(
            "Record \(response.sequence) is a part of the running temp basal of \(dose.startDate), from \(record.startTime) " +
                "to \(record.endTime)\(Self.isPatchMidnight(record.endTime, utcOffset: utcOffset) ? " (patch-local midnight)" : ""), " +
                "delivered \(record.delivered) U: kept, to be summed with the rest as it ends"
        )
        return "part of running temp basal \(dose.startDate)"
    }

    // MARK: - Temp basal ends

    internal final class TempBasalEnd {
        let dose: UnfinalizedDose
        let patchEnd: Date?
        var lastRecord: Int? {
            named.value.lastRecord
        }

        var awaitsRecord: Bool {
            named.value.awaits
        }

        let awaitsAfterUptime: TimeInterval?

        private let named: Locked<(lastRecord: Int?, awaits: Bool)>
        let readsOpenEnds: Bool
        var then: [NewPumpEvent] = []
        var bolusReports: [NewPumpEvent] = []

        init(
            dose: UnfinalizedDose,
            patchEnd: Date?,
            lastRecord: Int?,
            readsOpenEnds: Bool = true,
            awaitsRecord: Bool = false,
            awaitsAfterUptime: TimeInterval? = nil
        ) {
            self.dose = dose
            self.patchEnd = patchEnd
            named = Locked((lastRecord, awaitsRecord && lastRecord == nil))
            self.readsOpenEnds = readsOpenEnds
            self.awaitsAfterUptime = awaitsAfterUptime
        }

        fileprivate func name(_ record: Int) {
            named.value = (record, false)
        }
    }

    internal var pendingTempBasalEnd: TempBasalEnd? {
        doseReportLock.withLock { pendingTempBasalEndStorage }
    }

    /// At most this many records are read for a temp basal as it ends - its parts and a bolus or two: a backlog is left
    /// to the record sync, and our estimate stands in
    internal static let tempBasalEndMaxRecords = 8

    /// How long one record may take to come back as a temp basal ends: 4 to 9 s on a slow link (a fragment every 1.3 s
    /// or so, device logs 2026-10). A link that does not answer by then is not waited on any longer.
    internal static let tempBasalEndRecordTimeout: TimeInterval = 10

    /// How long the records of a temp basal as it ends may take to read, all of them: the command that ended it - and the
    /// loop waiting on it - is held up meanwhile. Two records' worth, for one whose parts the patch split at midnight, or
    /// with a bolus's record ahead of its own: the reading stops as soon as the ones read settle it. Past it, our
    /// estimate stands in.
    internal static let tempBasalEndReadBudget: TimeInterval = 2 * tempBasalEndRecordTimeout

    /// The same, read off a command, the patch suspended - halted or told to - and no command waiting for the link
    /// (`readsLongerAsTempBasalEnds`): nothing the loop sends can deliver meanwhile, nor is held up, and the host has
    /// the temp basal delivering through the suspension until its final - IOB overstated, never understated. A slow
    /// link takes 4 to 7 s a record (device 2026-10-22 20:18:59-20:19:20: four in 21 s, past `tempBasalEndReadBudget`).
    /// Checked before each record: a command come meanwhile waits for the one in flight at most, as within the budget.
    internal static let tempBasalEndSuspendedReadBudget: TimeInterval = 6 * tempBasalEndRecordTimeout

    internal var readsLongerAsTempBasalEnds: Bool {
        doseReportLock.withLock { state.basalDose.type == .suspend } && !isCommandActive && !isLoopWaiting
    }

    /// No record is asked for with less of that budget left than a round trip takes
    internal static let tempBasalEndRecordReadMinimum: TimeInterval = 1.5

    internal func beginTempBasalEnd(
        endedAt: Date,
        patchEnd: Date?,
        lastRecord: Int?,
        readsOpenEnds: Bool = true,
        awaitsRecordAfter receivedUptime: TimeInterval? = nil,
        then next: (dose: UnfinalizedDose, event: NewPumpEvent)
    ) -> Bool {
        doseReportLock.withLock { () -> Bool in
            let dose = state.basalDose
            guard dose.type == .tempBasal, !dose.isFinished else {
                return false
            }

            if pendingTempBasalEndStorage != nil {
                emitPumpEvents([])
            }

            dose.finish(endedAt >= dose.estimatedEndDate ? .completed : .cancelled, endedAt: endedAt, at: now())
            let awaitsRecord = receivedUptime != nil && lastRecord == nil
            if let lastRecord {
                dose.noteEndRead(lastRecord: lastRecord, patchEnd: patchEnd)
            } else if awaitsRecord {
                dose.noteEndAwaitsRecord(patchEnd: patchEnd)
            }
            state.mutateAwaitingRecord { doses in
                guard !doses.contains(where: { $0 === dose }) else {
                    return
                }
                doses.append(dose)
            }
            let ending = TempBasalEnd(
                dose: dose,
                patchEnd: patchEnd,
                lastRecord: lastRecord,
                readsOpenEnds: readsOpenEnds,
                awaitsRecord: awaitsRecord,
                awaitsAfterUptime: receivedUptime
            )
            pendingTempBasalEndStorage = ending
            hold(next, after: ending)

            if awaitsRecord {
                log.info(
                    "Temp basal of \(dose.startDate) ended at \(endedAt), its status naming no record: reported once its " +
                        "records up to the one the next status names are read, \(Int(Self.tempBasalEndRecordWait)) s at most"
                )
                boundTheWaitForItsRecord(ending, after: Self.tempBasalEndRecordWait)
            } else {
                log.info(
                    "Temp basal of \(dose.startDate) ended at \(endedAt), reported once its records up to " +
                        "\(lastRecord.map { "#\($0)" } ?? "-") are read"
                )
            }
            return true
        }
    }

    internal func namesRecordOfTempBasalEnd(_ newest: Int, patchId: UInt64, receivedUptime: TimeInterval) -> Bool {
        doseReportLock.withLock { () -> Bool in
            guard let ending = pendingTempBasalEndStorage, ending.awaitsRecord, !state.patchSessionEnded,
                  !state.patchId.isEmpty, RecordSyncer.isSamePatch(patchId, state.patchId.toUInt64())
            else {
                return false
            }
            guard newest > state.syncedSequenceNumber, ending.awaitsAfterUptime.map({ receivedUptime >= $0 }) ?? true else {
                log.info(
                    "A status names record #\(newest), from before the temp basal of \(ending.dose.startDate) ended - " +
                        "read up to #\(state.syncedSequenceNumber): waiting on for one that names its record"
                )
                return false
            }
            ending.name(newest)
            ending.dose.noteEndRead(lastRecord: newest, patchEnd: ending.patchEnd)
            log.info("A status names record #\(newest): the records of the temp basal of \(ending.dose.startDate) are read up to it")
            return true
        }
    }

    @discardableResult internal func askForTheRecordOfTheWaitingEnd() -> Bool {
        guard let ending = pendingTempBasalEnd, ending.awaitsRecord else {
            return false
        }
        log.info("Asking for a full status in the command: it names the record of the temp basal of \(ending.dose.startDate)")

        let result = link.write(SynchronizePacket(), timeout: Self.tempBasalEndRecordTimeout)
        guard case let .success(data) = result, let response = data as? SynchronizePacketResponse else {
            log.warning("The full status asked for did not come: the temp basal of \(ending.dose.startDate) waits on")
            return false
        }
        handleStatus(response, duringReconnect: false, fullSync: true)
        return !ending.awaitsRecord
    }

    private func boundTheWaitForItsRecord(_ ending: TempBasalEnd, after delay: TimeInterval) {
        tempBasalEndQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.backgroundReadsStopped.value else {
                return
            }
            self.doseReportLock.withLock {
                guard self.pendingTempBasalEndStorage === ending, ending.awaitsRecord else {
                    return
                }
                _ = self.settleTempBasalEnd(
                    ending,
                    records: [],
                    unread: "no status named its record within \(Int(Self.tempBasalEndRecordWait)) s of its end"
                )
            }
        }
    }

    internal static var tempBasalEndRecordWait: TimeInterval = tempBasalEndFromLastRunLinkWait

    internal func takeOverTempBasalEndFromLastRun() {
        doseReportLock.withLock {
            guard !state.patchId.isEmpty, !state.patchSessionEnded else {
                return
            }
            let checkedAt = now()
            let waiting = state.awaitingRecord.filter { dose in
                let ended = dose.snapshot
                guard dose.type == .tempBasal, !ended.isFinalized, !ended.endedOpen,
                      ended.endReadLastRecord != nil || ended.endReadAwaitsRecord, let finishedAt = ended.finishedAt
                else {
                    return false
                }
                let age = checkedAt.timeIntervalSince(finishedAt)
                guard age >= 0, age < Self.tempBasalEndFromLastRunLinkWait else {
                    return false
                }
                return RecordSyncer.fallbackRule(since: finishedAt, caughtUp: isCaughtUp(after: finishedAt), now: checkedAt) == nil
            }
            guard let dose = waiting.max(by: { $0.startDate < $1.startDate }), let finishedAt = dose.snapshot.finishedAt else {
                return
            }
            let lastRecord = dose.snapshot.endReadLastRecord

            let ending = TempBasalEnd(
                dose: dose,
                patchEnd: dose.snapshot.endReadPatchEnd,
                lastRecord: lastRecord,
                awaitsRecord: dose.snapshot.endReadAwaitsRecord
            )
            ending.then = state.heldBasalDoses.filter { $0.heldAt >= finishedAt && $0.dose.startDate >= dose.startDate }
                .map(\.dose).compactMap(Self.heldEvent(of:))
            pendingTempBasalEndStorage = ending
            tempBasalEndFromLastRun = (ending, state.patchId, checkedAt)
            if let lastRecord {
                log.info(
                    "The temp basal of \(dose.startDate) was saved as its records up to #\(lastRecord) were read: read on the " +
                        "first link, \(ending.then.count) dose(s) held back behind its final"
                )
            } else {
                log.info(
                    "The temp basal of \(dose.startDate) was saved waiting for a status to name its record: read once one " +
                        "does, \(ending.then.count) dose(s) held back behind its final"
                )
                let waited = max(0, checkedAt.timeIntervalSince(finishedAt))
                boundTheWaitForItsRecord(ending, after: max(0, Self.tempBasalEndRecordWait - waited))
            }

            tempBasalEndQueue.asyncAfter(deadline: .now() + Self.tempBasalEndFromLastRunCheckDelay) { [weak self] in
                guard let self, !self.backgroundReadsStopped.value else {
                    return
                }
                self.doseReportLock.withLock {
                    self.giveUpOnTempBasalEndFromLastRun(ending)
                }
            }
        }
    }

    internal func giveUpOnTempBasalEndFromLastRun(_ ending: TempBasalEnd) {
        guard tempBasalEndFromLastRun?.ending === ending else {
            return
        }
        tempBasalEndFromLastRun = nil
        _ = settleTempBasalEnd(
            ending,
            records: [],
            unread: "no status came within \(Int(Self.tempBasalEndFromLastRunLinkWait)) s of the restart to read them on"
        )
    }

    internal func noteTempBasalEndReadBegins(_ ending: TempBasalEnd) {
        doseReportLock.withLock {
            if tempBasalEndFromLastRun?.ending === ending {
                tempBasalEndFromLastRun = nil
            }
            if tempBasalEndAwaitingBolus === ending {
                tempBasalEndAwaitingBolus = nil
            }
        }
    }

    /// No status within this long of a restart, the temp basal restored waiting on its read goes final from our
    /// estimate - see `takeOverTempBasalEndFromLastRun`. The patch is back within seconds of a relaunch in reach (device
    /// log 2026-10-20 13:38:37, its status 2 s later). Past that it may be out of reach for long - and the suspend held
    /// behind it, which the host would otherwise have again within `unconfirmedFinalsResendInterval`, is worth more
    /// than the record: kept from the host, it has the temp basal deliver through the suspension, an error growing by
    /// the minute, while our estimate is off by the temp basal's rate × the age of its last status at most. Checked
    /// as it runs out, on a timer set at the restart (`tempBasalEndFromLastRunCheckDelay`) - and where the finals the
    /// host has yet to confirm are sent again, which needs no link (`resendUnacknowledgedFinalsIfDue`): the loop's
    /// every run. Nor is one restored that ended this long ago: a run before waited it out already.
    internal static let tempBasalEndFromLastRunLinkWait: TimeInterval = unconfirmedFinalsResendInterval

    internal static var tempBasalEndFromLastRunCheckDelay: TimeInterval = tempBasalEndFromLastRunLinkWait

    internal func readsTempBasalEndFromLastRun() -> Bool {
        doseReportLock.withLock { () -> Bool in
            guard let restored = tempBasalEndFromLastRun else {
                return false
            }
            tempBasalEndFromLastRun = nil
            guard pendingTempBasalEndStorage === restored.ending else {
                return false
            }
            guard state.patchId == restored.patchId, !state.patchSessionEnded else {
                _ = settleTempBasalEnd(restored.ending, records: [], unread: "the patch session ended")
                return false
            }
            return true
        }
    }

    internal func finishPendingTempBasalEndIfFree() -> Bool {
        withCommandLockIfFree {
            RecordSyncer.finishTempBasalEnd(pumpManager: self)
        } != nil
    }

    internal func finishPendingTempBasalEndSoon() {
        tempBasalEndQueue.async { [weak self] in
            guard let self else {
                return
            }

            let deadline = Date.now.addingTimeInterval(Self.commandActivityTimeout)
            while self.isCommandActive, Date.now < deadline, !self.backgroundReadsStopped.value {
                Thread.sleep(forTimeInterval: 0.2)
            }
            guard !self.backgroundReadsStopped.value else {
                return
            }

            let read = self.withCommandLock(waits: false) {
                RecordSyncer.finishTempBasalEnd(pumpManager: self)
            }
            if !read, let ending = self.pendingTempBasalEnd {
                _ = self.settleTempBasalEnd(ending, records: [], unread: "another operation held the patch")
            }
        }
    }

    internal func readsTempBasalEndAfterBolus(_ ending: TempBasalEnd) -> Bool {
        doseReportLock.withLock { () -> Bool in
            guard pendingTempBasalEndStorage === ending, let bolus = state.bolusDose, !bolus.isFinished,
                  lastRecordToRead(for: ending) != nil
            else {
                return false
            }
            guard tempBasalEndAwaitingBolus !== ending else {
                return true
            }
            tempBasalEndAwaitingBolus = ending
            log.info("A bolus is running: the records of the temp basal of \(ending.dose.startDate) are read once it is over")

            tempBasalEndQueue.asyncAfter(deadline: .now() + Self.tempBasalEndBolusWait) { [weak self] in
                guard let self, !self.backgroundReadsStopped.value else {
                    return
                }
                self.doseReportLock.withLock {
                    guard self.tempBasalEndAwaitingBolus === ending else {
                        return
                    }
                    self.tempBasalEndAwaitingBolus = nil
                    _ = self.settleTempBasalEnd(
                        ending,
                        records: [],
                        unread: "the bolus running as it ended was not over within \(Int(Self.tempBasalEndBolusWait)) s"
                    )
                }
            }
            return true
        }
    }

    internal static var tempBasalEndBolusWait: TimeInterval = tempBasalEndFromLastRunLinkWait

    internal func readTempBasalEndAfterBolus() {
        let due = doseReportLock.withLock { () -> Bool in
            guard let ending = tempBasalEndAwaitingBolus, state.bolusDose.map(\.isFinished) ?? true else {
                return false
            }
            tempBasalEndAwaitingBolus = nil
            return pendingTempBasalEndStorage === ending
        }
        if due {
            finishPendingTempBasalEndSoon()
        }
    }

    internal func settleTempBasalEnd(_ ending: TempBasalEnd, records: [GetRecordResponse], unread: String?) -> [Int: String] {
        doseReportLock.withLock { () -> [Int: String] in
            guard pendingTempBasalEndStorage === ending else {
                return [:]
            }
            pendingTempBasalEndStorage = nil
            if tempBasalEndFromLastRun?.ending === ending {
                tempBasalEndFromLastRun = nil
            }
            if tempBasalEndAwaitingBolus === ending {
                tempBasalEndAwaitingBolus = nil
            }

            let dose = ending.dose
            var events: [NewPumpEvent] = []
            var outcomes: [Int: String] = [:]

            if state.unconfirmedTempBasal != nil {
                let patchId = state.patchId.toUInt64()
                for response in records.sorted(by: { $0.sequence < $1.sequence })
                    where RecordSyncer.isSamePatch(response.patchId, patchId)
                {
                    guard case let .basal(record) = response.record, record.type == .ABSOLUTE_TEMP,
                          let finalized = finalizeUnconfirmedTempBasal(from: record, sequence: response.sequence, ending: true)
                    else {
                        continue
                    }
                    events += finalized.events
                    outcomes[response.sequence] = finalized.outcome
                    break
                }
            }

            for open in openTempBasalEnds {
                if let parts = openTempBasalParts(of: open, in: records, logging: true) {
                    if let final = finalizeOpen(open, from: parts) {
                        events.append(final)
                    }
                    for sequence in parts.sequences {
                        outcomes[sequence] = "finalized temp basal \(open.startDate)"
                    }
                } else if let final = estimateFinal(
                    open,
                    because: unread ?? "its records do not add up, and the temp basal of \(dose.startDate) after it ended"
                ) {
                    events.append(final)
                }
            }

            if unread == nil, let lastRecord = ending.lastRecord,
               let parts = tempBasalParts(of: dose, in: records, endingAt: ending.patchEnd, through: lastRecord)
            {
                log.info(
                    "Record(s) \(parts.sequences.map(String.init).joined(separator: ", ")) finalize the temp basal of " +
                        "\(dose.startDate): \(String(format: "%.1f", parts.duration / 60)) min on the patch, delivered " +
                        "\(parts.delivered) U by its records - ended at \(dose.observedEndDate.map { "\($0)" } ?? "-"), " +
                        "where what followed it starts"
                )
                let recorded = recordedEnd(of: dose, parts, in: records, before: ending.then.first?.date)
                if recorded != nil, let next = ending.then.first?.date {
                    for following in [state.basalDose] + state.heldBasalDoses.map(\.dose)
                        where following.type != .tempBasal && following.startDate == next
                    {
                        following.forgetPumpStartTime()
                    }
                }
                if let final = finalize(dose, deliveredUnits: parts.delivered, endDate: recorded, .byRecord) {
                    events.append(final)
                }
                for sequence in parts.sequences {
                    outcomes[sequence] = "finalized temp basal \(dose.startDate)"
                }
            } else if let final = estimateFinal(
                dose,
                because: unread ?? (ending.lastRecord == nil ? "no record of its end is known" : "its records do not add up")
            ) {
                events.append(final)
            }

            emitPumpEvents(events + ending.then + ending.bolusReports)
            return outcomes
        }
    }

    internal func lastRecordToRead(for ending: TempBasalEnd) -> Int? {
        if let last = ending.lastRecord {
            return last
        }
        guard ending.readsOpenEnds, !ending.awaitsRecord else {
            return nil
        }
        let unconfirmed = doseReportLock.withLock { () -> Int? in
            guard let pending = state.unconfirmedTempBasal, pending.snapshot.endRecord == nil else {
                return nil
            }
            return state.currentSequenceNumber
        }
        return [lastRecordOfOpenTempBasalEnds, unconfirmed].compactMap { $0 }.max()
    }

    private func recordedEnd(
        of dose: UnfinalizedDose,
        _ parts: (delivered: Double, duration: TimeInterval, sequences: [Int], end: Date),
        in records: [GetRecordResponse],
        before next: Date?
    ) -> Date? {
        guard parts.duration >= Self.shortestComputedDuration, !dose.snapshot.firstSegmentUncertain else {
            return nil
        }
        let recorded = dose.startDate.addingTimeInterval(parts.duration)
        let observed = dose.tempBasalEnd(of: dose.snapshot)
        if recorded.timeIntervalSince(observed) > Self.patchEndTolerance {
            let end = next.map { min(recorded, $0) } ?? recorded
            log.warning(
                "The records of the temp basal of \(dose.startDate) run \(Int(recorded.timeIntervalSince(observed))) s past " +
                    "where we took it to end, \(observed): it ends at \(end)"
            )
            return end
        }
        guard observed.timeIntervalSince(recorded) > Self.patchEndTolerance else {
            return nil
        }
        if let last = records.first(where: { $0.sequence == parts.sequences.last }), case let .basal(record) = last.record,
           record.endReason?.isSuspendedByPump() == true
        {
            return nil
        }
        log.warning(
            "The records of the temp basal of \(dose.startDate) end at \(recorded) on our clock, \(Int(observed.timeIntervalSince(recorded))) s " +
                "before we saw it end: the patch had stopped it then - it ends there, and the schedule ran since"
        )
        return recorded
    }

    internal func settlesTempBasalEnd(_ ending: TempBasalEnd, records: [GetRecordResponse]) -> Bool {
        doseReportLock.withLock { () -> Bool in
            guard openTempBasalEnds.allSatisfy({ openTempBasalParts(of: $0, in: records) != nil }) else {
                return false
            }
            guard let lastRecord = ending.lastRecord else {
                return true
            }
            guard let parts = tempBasalParts(of: ending.dose, in: records, endingAt: ending.patchEnd, through: lastRecord, logging: false)
            else {
                return false
            }

            if let patchEnd = ending.patchEnd {
                return abs(parts.end.timeIntervalSince(patchEnd)) <= RecordSyncer.tempBasalStartTolerance
            }

            guard let last = records.first(where: { $0.sequence == parts.sequences.last }),
                  case let .basal(record) = last.record
            else {
                return false
            }
            return record.endReason?.isSuspendedByPump() == true
        }
    }

    internal func tempBasalParts(
        of dose: UnfinalizedDose,
        in records: [GetRecordResponse],
        endingAt patchEnd: Date?,
        through lastRecord: Int? = nil,
        logging: Bool = true
    ) -> (delivered: Double, duration: TimeInterval, sequences: [Int], end: Date)? {
        let tolerance = RecordSyncer.tempBasalStartTolerance
        let snapshot = dose.snapshot
        let log = logging ? self.log : nil
        guard !snapshot.recordMatchDisabled, let pumpStartTime = snapshot.pumpStartTime else {
            log?.info(
                "The temp basal of \(dose.startDate) is not taken from its records: " +
                    (snapshot.recordMatchDisabled ? "they do not start where its patch start says" : "no patch start")
            )
            return nil
        }

        let patchId = state.patchId.toUInt64()
        var parts: [UnfinalizedDose.RecordedPart] = []
        for kept in snapshot.recordedParts {
            let partStart = parts.last?.end ?? pumpStartTime
            guard RecordSyncer.isSamePatch(kept.patchId, patchId), abs(kept.start.timeIntervalSince(partStart)) <= tolerance else {
                log?.warning(
                    "Record \(kept.sequence), a part of the temp basal of \(dose.startDate) read as it ran, is of patch " +
                        "\(kept.patchId) from \(kept.start): not where the part before it ended (\(partStart)), or not this patch"
                )
                return nil
            }
            parts.append(kept)
        }

        for response in records where !parts.contains(where: { $0.sequence == response.sequence }) {
            if let patchEnd, let last = parts.last, abs(last.end.timeIntervalSince(patchEnd)) <= tolerance {
                break
            }
            if let lastRecord, response.sequence > lastRecord {
                continue
            }
            guard case let .basal(record) = response.record, record.type == .ABSOLUTE_TEMP,
                  RecordSyncer.steps(record.rate) == RecordSyncer.steps(dose.value)
            else {
                continue
            }

            let part = UnfinalizedDose.RecordedPart(
                sequence: response.sequence,
                patchId: response.patchId & 0xFFFF,
                start: record.startTime,
                end: record.endTime,
                delivered: record.delivered
            )
            if let previous = parts.last {
                guard abs(record.startTime.timeIntervalSince(previous.end)) <= tolerance else {
                    log?.warning(
                        "Record \(response.sequence) of a temp basal at its rate starts at \(record.startTime), not where " +
                            "the part of the temp basal of \(dose.startDate) before it ended (\(previous.end))"
                    )
                    return nil
                }
                parts.append(part)
            } else if abs(record.startTime.timeIntervalSince(pumpStartTime)) <= tolerance {
                parts.append(part)
            }
        }

        guard let first = parts.first, let last = parts.last else {
            log?.warning("No record read starts where the temp basal of \(dose.startDate) did (\(pumpStartTime))")
            return nil
        }

        let ranItsCourse = pumpStartTime.addingTimeInterval(dose.estimatedEndDate.timeIntervalSince(dose.startDate))
        guard patchEnd.map({ abs(last.end.timeIntervalSince($0)) <= tolerance }) ?? true ||
            abs(last.end.timeIntervalSince(ranItsCourse)) <= tolerance
        else {
            log?.warning(
                "The records of the temp basal of \(dose.startDate) end at \(last.end), not where it ended " +
                    "(\(patchEnd.map { "\($0)" } ?? "-"))"
            )
            return nil
        }

        let delivered = parts.reduce(0) { $0 + $1.delivered }
        return (delivered.rounded(toPlaces: 2), last.end.timeIntervalSince(first.start), parts.map(\.sequence), last.end)
    }

    @discardableResult internal func estimateFinal(_ dose: UnfinalizedDose, because reason: String) -> NewPumpEvent? {
        let snapshot = dose.snapshot
        guard !snapshot.isFinalized else {
            return nil
        }

        let skew = state.patchClockSkew
        let start = snapshot.pumpStartTime ?? dose.startDate.addingTimeInterval(skew)
        let end = dose.tempBasalEnd(of: snapshot).addingTimeInterval(skew)
        let utcOffset = state.patchUTCOffset ?? TimeInterval(TimeZone.current.secondsFromGMT())
        let restarted = Self.crossesPatchMidnight(from: start, to: end, utcOffset: utcOffset)
        var until: Date?
        if snapshot.endedOpen, !snapshot.firstSegmentUncertain, let patchEnd = snapshot.patchEndTime,
           let pumpStartTime = snapshot.pumpStartTime
        {
            until = dose.startDate.addingTimeInterval(max(0, patchEnd.timeIntervalSince(pumpStartTime)))
        }
        let estimate = dose.tempBasalEstimate(of: snapshot, restarted: restarted, until: until)

        guard let event = finalize(dose, deliveredUnits: estimate.units, .byEstimate) else {
            return nil
        }

        log.warning(
            "Finalized the temp basal of \(dose.startDate) (\(snapshot.finishReason?.rawValue ?? "-")) without its records, " +
                "\(reason): \(estimate.units) U by our estimate, from its \(estimate.source.rawValue)" +
                (restarted ? " - it ran across patch-local midnight" : "")
        )
        return event
    }
}
