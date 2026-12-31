import LoopKit

public extension MedtrumPumpManager {
    /// How much earlier than when its command went out an unanswered temp basal is dated from the start its segment or
    /// record shows: the skew is known to a few seconds only
    internal static let unansweredStartSlack: TimeInterval = 5

    internal func holdForUnconfirmedRead(_ dose: UnfinalizedDose) -> Bool {
        if !heldForUnconfirmedRead.isEmpty {
            holdWithTheHeld(dose)
            return true
        }
        guard state.unconfirmedTempBasal != nil, state.currentSequenceNumber > state.syncedSequenceNumber,
              pendingTempBasalEndStorage == nil, state.bolusDose == nil
        else {
            return false
        }
        log.info("Holding the suspend of \(dose.startDate) back until the records of the temp basal whose command went unanswered are read")
        state.heldBasalDoses.append(HeldBasalDose(dose: dose, heldAt: now()))
        heldForUnconfirmedRead.append(dose)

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
            let held = self.doseReportLock.withLock { !self.heldForUnconfirmedRead.isEmpty }
            guard held else {
                return
            }
            self.withCommandLock {
                RecordSyncer.readInCommand(
                    pumpManager: self,
                    through: self.state.currentSequenceNumber,
                    until: self.now().addingTimeInterval(Self.tempBasalEndReadBudget),
                    of: "the temp basal whose command went unanswered, a suspend held back"
                )
            }
            self.releaseHeldForUnconfirmedRead()
        }
        return true
    }

    internal func holdWithHeldSuspend(_ dose: UnfinalizedDose) -> Bool {
        guard dose.type == .resume, !heldForUnconfirmedRead.isEmpty else {
            return false
        }
        holdWithTheHeld(dose)
        return true
    }

    private func holdWithTheHeld(_ dose: UnfinalizedDose) {
        log.info("Holding the \(dose.type.rawValue) of \(dose.startDate) back with the suspend held for the records of the temp basal whose command went unanswered")
        let first = heldForUnconfirmedRead.first
        let heldAt = state.heldBasalDoses.first { $0.dose === first }?.heldAt ?? now()
        state.heldBasalDoses.append(HeldBasalDose(dose: dose, heldAt: heldAt))
        heldForUnconfirmedRead.append(dose)
    }

    internal func releaseHeldAfterUnconfirmedRead() {
        readUnconfirmedTempBasalsRecords(through: state.currentSequenceNumber)
        releaseHeldForUnconfirmedRead()
    }

    internal func releaseHeldForUnconfirmedRead() {
        let released = doseReportLock.withLock { () -> Bool in
            guard !heldForUnconfirmedRead.isEmpty else {
                return false
            }
            heldForUnconfirmedRead = []
            return true
        }
        guard released else {
            return
        }
        emitPumpEvents([])
        notifyStateDidChange()
    }

    internal func releaseHeldForTheSessionEnd() {
        guard !heldForUnconfirmedRead.isEmpty else {
            return
        }
        log.info("The patch session ends: what was held back for the records of the temp basal whose command went unanswered goes out now")
        heldForUnconfirmedRead = []
    }

    internal func readUnconfirmedTempBasalsRecords(through last: Int) {
        let due = doseReportLock.withLock { () -> Bool in
            let running = state.basalDose
            return state.unconfirmedTempBasal != nil && pendingTempBasalEndStorage == nil
                && (running.type != .tempBasal || running.isFinished) && state.bolusDose == nil
                && last > state.syncedSequenceNumber
        }
        guard due else {
            return
        }

        handOverState(before: "reading the records of the temp basal whose command went unanswered")
        RecordSyncer.readInCommand(
            pumpManager: self,
            through: last,
            until: now().addingTimeInterval(Self.tempBasalEndReadBudget),
            of: "the temp basal whose command went unanswered"
        )
    }

    // MARK: - Temp basal whose command went unanswered

    internal func keepUnconfirmedTempBasal(
        _ dose: UnfinalizedDose,
        sentAt: Date,
        sentUptime: TimeInterval?,
        sequenceAtSend: Int,
        priorSegmentStart: Date?,
        basalBefore: Date?,
        basalBeforeOnPatch: Date?
    ) -> Bool {
        dose.noteCommand(
            sentAt: sentAt,
            uptime: sentUptime,
            sequence: sequenceAtSend,
            priorSegmentStart: priorSegmentStart,
            basalBefore: basalBefore,
            basalBeforeOnPatch: basalBeforeOnPatch
        )

        let kept = doseReportLock.withLock { () -> Bool in
            guard !state.patchSessionEnded else {
                state.pendingTempBasal = nil
                return false
            }
            keepUnconfirmed(dose, .unanswered)
            return true
        }

        guard kept else {
            log.warning(
                "Temp basal of \(dose.value) U/h went out unanswered as the patch session ended: sent to the old patch, not kept"
            )
            handOverState(before: "failing the temp basal")
            return false
        }

        log.error(
            "Temp basal of \(dose.value) U/h went out unanswered: kept unreported until a status shows it running, or its " +
                "record turns up"
        )
        notifyStateDidChange()
        return true
    }

    private func keepUnconfirmed(_ dose: UnfinalizedDose, _ cause: UncertainDelivery.Cause) {
        if let superseded = state.unconfirmedTempBasal {
            log.warning("The unconfirmed temp basal of \(superseded.value) U/h sent \(superseded.sentAt.map { "\($0)" } ?? "-") is superseded")
            settleUncertainDeliveries(of: superseded, .notConfirmed)
        }
        state.unconfirmedTempBasal = dose
        state.pendingTempBasal = nil
        noteUncertainDelivery(.tempBasal, cause, of: dose)
        state.skippedRecordSequences = []
        state.basalState = .tempBasal
    }

    internal func takeOverPendingTempBasal() {
        doseReportLock.withLock {
            guard let pending = state.pendingTempBasal else {
                return
            }

            guard !state.patchSessionEnded else {
                log.warning(
                    "The temp basal of \(pending.unitsPerHour) U/h sent at \(pending.sentAt) was pending as the patch session " +
                        "ended: sent to the old patch, not ours - dropped"
                )
                state.pendingTempBasal = nil
                return
            }

            let registered = ([state.basalDose, state.unconfirmedTempBasal].compactMap { $0 } + state.awaitingRecord).contains { dose in
                dose.type == .tempBasal && dose.sentAt == pending.sentAt
            }
            guard !registered else {
                log.info("The temp basal of \(pending.unitsPerHour) U/h sent at \(pending.sentAt) was registered already")
                state.pendingTempBasal = nil
                return
            }

            let running = state.basalDose
            if let cancelledAt = pending.cancelledAt, running.type == .tempBasal, !running.isFinished,
               running.startDate < pending.sentAt
            {
                _ = endTempBasalFromEstimate(
                    endedAt: cancelledAt,
                    because: "the app stopped while the temp basal set after its cancel awaited its answer"
                )
                let scheduled = UnfinalizedDose(
                    basalRate: state.currentBaseBasalRate,
                    insulinType: state.insulinType,
                    startDate: cancelledAt
                )
                state.heldBasalDoses.append(HeldBasalDose(dose: scheduled, heldAt: now()))
                state.basalDose = scheduled
            }

            let dose = UnfinalizedDose(
                tempRate: pending.unitsPerHour,
                duration: pending.duration,
                insulinType: state.insulinType,
                automatic: pending.automatic,
                confirmation: .uncertain,
                startDate: pending.sentAt
            )
            dose.doseId = pending.doseId
            dose.noteCommand(
                sentAt: pending.sentAt,
                uptime: nil,
                sequence: pending.sequenceAtSend,
                priorSegmentStart: pending.priorSegmentStart,
                basalBefore: pending.cancelledAt ?? reportedBasalStart,
                basalBeforeOnPatch: pending.cancelledAt != nil ? pending.cancelSegmentStart : reportedBasalPatchStart
            )
            keepUnconfirmed(dose, .appRestarted)
            log.error(
                "The app stopped while the temp basal of \(pending.unitsPerHour) U/h sent at \(pending.sentAt) awaited its " +
                    "answer: it may be running. Kept unreported until a status shows it running, or its record turns up"
            )
        }
    }

    internal func noteAnsweredSegment(startingAt start: Date) {
        doseReportLock.withLock {
            noteSegmentStart(start)
            state.unconfirmedTempBasal?.noteLaterSegment(startingAt: start)
        }
    }

    internal func unconfirmedTempBasalEnd(_ pending: UnfinalizedDose) -> Date {
        let unconfirmed = pending.snapshot
        guard let later = unconfirmed.laterSegmentStart else {
            return pending.estimatedEndDate
        }
        guard let basalBefore = unconfirmed.basalBefore, let onPatch = unconfirmed.basalBeforeOnPatch else {
            return patchTimeOnOurClock(later, notBefore: pending.startDate, notAfter: pending.estimatedEndDate)
        }
        let end = basalBefore.addingTimeInterval(later.timeIntervalSince(onPatch))
        return max(min(end, pending.estimatedEndDate), pending.startDate)
    }

    @discardableResult internal func noteSegmentAfterUnconfirmedTempBasal(
        startingAt start: Date,
        receivedAt: Date,
        receivedUptime: TimeInterval
    ) -> Bool {
        doseReportLock.withLock { () -> Bool in
            guard let pending = state.unconfirmedTempBasal else {
                return true
            }

            let unconfirmed = pending.snapshot
            let writtenAt = unconfirmed.writtenAt ?? unconfirmed.sentAt ?? pending.startDate
            let afterTheCommand = unansweredStartOffset(of: unconfirmed, sentAt: writtenAt, patchTime: start) > Self.unansweredStartSlack
            guard let prior = unconfirmed.priorSegmentStart, start > prior, afterTheCommand,
                  !Self.statusPredatesCommand(of: unconfirmed, receivedAt: receivedAt, receivedUptime: receivedUptime)
            else {
                return false
            }

            if unconfirmed.laterSegmentStart.map({ start < $0 }) ?? true {
                log.info("A segment from \(start) began after the unconfirmed temp basal's command: it ended by then, if it ran")
            }
            pending.noteLaterSegment(startingAt: start)
            return true
        }
    }

    internal func isCancelInFlight(of dose: UnfinalizedDose) -> Bool {
        tempBasalCancelInFlight === dose
    }

    internal func setAsideForTheCancel(_ basal: BasalData, receivedAt: Date, receivedUptime: TimeInterval) {
        scheduleSetAsideForTheCancel = (basal, receivedAt, receivedUptime)
    }

    internal func takeScheduleSetAsideForTheCancel() {
        let setAside = doseReportLock.withLock { () -> (basal: BasalData, receivedAt: Date, receivedUptime: TimeInterval)? in
            tempBasalCancelInFlight = nil
            defer { scheduleSetAsideForTheCancel = nil }
            return scheduleSetAsideForTheCancel
        }
        guard let setAside else {
            return
        }
        StateSyncer.replayScheduleSetAside(
            setAside.basal,
            receivedAt: setAside.receivedAt,
            receivedUptime: setAside.receivedUptime,
            pumpManager: self
        )
    }

    internal func noteSegmentStart(_ start: Date) {
        state.lastSegmentStart = max(state.lastSegmentStart ?? start, start)
    }

    internal func dropUnconfirmedTempBasal(because reason: String, neverRan: Bool = false) {
        guard let dose = state.unconfirmedTempBasal else {
            return
        }

        log.warning("Dropping the temp basal of \(dose.value) U/h whose command went unanswered, \(reason)")
        settleUncertainDeliveries(of: dose, neverRan ? .neverRan : .notConfirmed)
        state.unconfirmedTempBasal = nil
    }

    internal func dropUnconfirmedTempBasalShownRunning(_ pending: UnfinalizedDose, from shownFrom: Date) {
        log.error(
            "The temp basal of \(pending.value) U/h whose command went unanswered ran - a status showed it from \(shownFrom) " +
                "- and no record read since it ended is its: what it delivered is not counted"
        )
        let key = UncertainDelivery.DoseKey(pending)
        state.mutateUncertainDeliveries { deliveries in
            for index in deliveries.indices where deliveries[index].kind == .tempBasal && deliveries[index].isOf(key) &&
                !deliveries[index].isSettled
            {
                deliveries[index].outcome = .notCounted
                deliveries[index].settledAt = now()
            }
        }
        state.unconfirmedTempBasal = nil
        pumpDelegate.notify { delegate in
            await delegate?.pumpManager(self, didError: .uncertainDelivery)
        }
    }

    internal func followTempBasalSegment(_ basal: BasalData, fullSync: Bool, receivedAt: Date, receivedUptime: TimeInterval) {
        doseReportLock.withLock {
            guard !state.patchSessionEnded else {
                log.info("Status shows a \(basal.type) segment at \(basal.rate) U/h from \(basal.startTime), no session runs: not followed")
                return
            }
            let dose = state.basalDose
            let running = dose.snapshot

            if dose.type != .suspend {
                state.basalState = .tempBasal
            }
            let isOurRate = basal.type == .ABSOLUTE_TEMP && RecordSyncer.steps(basal.rate) == RecordSyncer.steps(dose.value)

            if dose.type == .tempBasal, !running.isFinished {
                if let pumpStartTime = running.pumpStartTime {
                    if isOurRate, abs(basal.startTime.timeIntervalSince(pumpStartTime)) <= RecordSyncer.tempBasalStartTolerance {
                        dose.noteStatusDelivery(basal.delivery, receivedAt: receivedAt)

                        if fullSync, let stopUnansweredAt = running.stopUnansweredAt, receivedAt > stopUnansweredAt,
                           dose.clearStopUnanswered()
                        {
                            noteCancelDidNotStop(dose)
                            log.info("A full status shows the temp basal of \(dose.startDate) still running after its unanswered cancel")
                        }
                        return
                    }
                } else if isOurRate, dose.setPumpStartTime(basal.startTime) {
                    dose.markFirstSegmentUncertain()
                    log.info("Adopted patch start \(basal.startTime) for the running temp basal")
                    dose.noteStatusDelivery(basal.delivery, receivedAt: receivedAt)
                    return
                }
            }

            guard let pending = state.unconfirmedTempBasal else {
                let utcOffset = state.patchUTCOffset ?? TimeInterval(TimeZone.current.secondsFromGMT())
                if dose.type == .tempBasal, isOurRate, !running.isFinished, let pumpStartTime = running.pumpStartTime,
                   basal.startTime > pumpStartTime,
                   Self.isPatchMidnight(basal.startTime, utcOffset: utcOffset) || running.recordMatchDisabled
                {
                    log.info(
                        "Status shows the temp basal of \(dose.startDate) restarted by the patch at \(basal.startTime) " +
                            "(patch-local midnight or a profile change), still running"
                    )
                } else if dose.type == .tempBasal, isOurRate, !running.isFinished {
                    log.info("Status shows a \(basal.type) segment at \(basal.rate) U/h from \(basal.startTime), not our temp basal")
                } else {
                    noteSegmentOfNoTempBasalOfOurs(basal, receivedAt: receivedAt, receivedUptime: receivedUptime)
                }
                return
            }

            if !confirmUnconfirmedTempBasal(pending, shownBy: basal, receivedAt: receivedAt) {
                noteSegmentAfterUnconfirmedTempBasal(startingAt: basal.startTime, receivedAt: receivedAt, receivedUptime: receivedUptime)
            }
        }
    }

    private func noteSegmentOfNoTempBasalOfOurs(_ basal: BasalData, receivedAt: Date, receivedUptime: TimeInterval) {
        let tolerance = RecordSyncer.tempBasalStartTolerance
        let running = state.basalDose.snapshot

        guard !state.patchSessionEnded, !state.patchId.isEmpty,
              UInt64(basal.patchId) & 0xFFFF == state.patchId.toUInt64() & 0xFFFF
        else {
            log.info("Status shows a \(basal.type) segment at \(basal.rate) U/h from \(basal.startTime) of patch \(basal.patchId), no session's of ours")
            return
        }
        if let pending = state.pendingTempBasal, RecordSyncer.steps(basal.rate) == RecordSyncer.steps(pending.unitsPerHour) {
            log.info("Status shows a \(basal.type) segment at \(basal.rate) U/h from \(basal.startTime): the temp basal being set")
            return
        }
        let predatesRunningBasal = running.sentAt == nil && state.basalDoseSince.map { receivedUptime < $0 } == true
        if Self.statusPredatesCommand(of: running, receivedAt: receivedAt, receivedUptime: receivedUptime) ||
            predatesRunningBasal || state.lastSegmentStart.map({ basal.startTime < $0 }) == true
        {
            log.info("Status shows a \(basal.type) segment at \(basal.rate) U/h from \(basal.startTime), from before the latest one known")
            return
        }
        if state.awaitingRecord.contains(where: { dose in
            dose.type == .tempBasal && dose.pumpStartTime.map { abs(basal.startTime.timeIntervalSince($0)) <= tolerance } == true
        }) {
            log.info("Status shows a \(basal.type) segment at \(basal.rate) U/h from \(basal.startTime): a temp basal of ours that ended")
            return
        }

        log.error(
            "Status shows the patch running a \(basal.type) segment at \(basal.rate) U/h from \(basal.startTime) that is none " +
                "of ours: what it delivers is not counted"
        )
        guard !unknownTempBasalSegments.contains(basal.startTime) else {
            return
        }
        unknownTempBasalSegments.insert(basal.startTime)

        let start = patchTimeOnOurClock(basal.startTime, notBefore: .distantPast, notAfter: receivedAt)
        var delivery = UncertainDelivery(
            kind: .tempBasal,
            cause: .unknownSegment,
            sentAt: start,
            amount: basal.rate,
            notedAt: now()
        )
        delivery.outcome = .notCounted
        delivery.settledAt = now()
        state.mutateUncertainDeliveries { deliveries in
            guard !deliveries.contains(where: { $0.cause == .unknownSegment && abs($0.sentAt.timeIntervalSince(start)) < 60 }) else {
                return
            }
            deliveries.append(delivery)
            while deliveries.count > Self.uncertainDeliveriesKept {
                deliveries.remove(at: deliveries.firstIndex(where: \.isSettled) ?? 0)
            }
        }

        pumpDelegate.notify { delegate in
            guard let delegate = delegate else {
                self.log.warning("No pump delegate, not notifying...")
                return
            }

            await delegate.pumpManager(self, didError: .uncertainDelivery)
        }
    }

    private func confirmUnconfirmedTempBasal(
        _ pending: UnfinalizedDose,
        shownBy basal: BasalData,
        receivedAt: Date
    ) -> Bool {
        let unconfirmed = pending.snapshot
        let isStale = state.lastSegmentStart.map { basal.startTime < $0 } == true
        guard basal.type == .ABSOLUTE_TEMP, RecordSyncer.steps(basal.rate) == RecordSyncer.steps(pending.value),
              let prior = unconfirmed.priorSegmentStart, basal.startTime >= prior,
              unconfirmed.laterSegmentStart.map({ basal.startTime < $0 }) ?? true
        else {
            log.info(
                "Status shows a \(basal.type) segment at \(basal.rate) U/h from \(basal.startTime): not the temp basal " +
                    "whose command went unanswered"
            )
            return false
        }

        guard !isStale else {
            log.warning(
                "Status shows the segment of the temp basal of \(pending.value) U/h whose command went unanswered, from " +
                    "\(basal.startTime) - late, a later segment is known: it ran, its record settles it"
            )
            pending.noteShownRunning(from: basal.startTime)
            return true
        }
        guard state.basalDose.type != .suspend, unconfirmed.laterSegmentStart == nil else {
            log.warning(
                "Status shows the segment of the temp basal of \(pending.value) U/h whose command went unanswered, from " +
                    "\(basal.startTime) - late, " +
                    (state.basalDose.type == .suspend ? "the patch suspended since" : "a segment begun after it is known") +
                    ": it ran, its record settles it"
            )
            pending.noteShownRunning(from: basal.startTime)
            return true
        }

        let sentAt = unconfirmed.sentAt ?? pending.startDate
        let restarted = unansweredStartOffset(of: unconfirmed, sentAt: sentAt, patchTime: basal.startTime) > Self.recordMatchWindow
        let start = restarted ? sentAt : unansweredStart(of: unconfirmed, sentAt: sentAt, patchTime: basal.startTime, notAfter: receivedAt)
        let tempBasalDose = UnfinalizedDose(
            tempRate: pending.value,
            duration: pending.estimatedEndDate.timeIntervalSince(pending.startDate),
            insulinType: pending.insulinType,
            automatic: pending.automatic,
            startDate: start
        )
        tempBasalDose.doseId = pending.doseId
        tempBasalDose.noteCommand(sentAt: sentAt, uptime: unconfirmed.sentUptime, sequence: unconfirmed.sequenceAtSend ?? 0)
        if let writtenAt = unconfirmed.writtenAt {
            tempBasalDose.noteWritten(at: writtenAt, uptime: unconfirmed.writtenUptime)
        }
        tempBasalDose.setPumpStartTime(basal.startTime)
        tempBasalDose.markFirstSegmentUncertain()

        if restarted || unconfirmed.recordMatchDisabled {
            tempBasalDose.disableRecordMatch()
            log.warning(
                "Status shows the temp basal of \(pending.value) U/h whose command went unanswered running since " +
                    "\(basal.startTime), \(restarted ? "a restart of it" : "split by a profile change"): reported from " +
                    "\(start) on, finalized from our estimate, not from its records"
            )
        } else {
            log.info(
                "Status shows the temp basal of \(pending.value) U/h whose command went unanswered running since " +
                    "\(basal.startTime): reported from \(start) on"
            )
        }

        var events = endTempBasalFromEstimate(endedAt: start, because: "the temp basal whose command went unanswered replaced it")
        events.append(NewPumpEvent.tempBasal(dose: tempBasalDose.toDoseEntry(isMutable: true)))

        state.unconfirmedTempBasal = nil
        state.basalDose = tempBasalDose
        state.basalState = .tempBasal
        state.lastSync = Date.now
        emitPumpEvents(events)
        return true
    }

    internal func finalizeUnconfirmedTempBasal(
        from record: BasalRecord,
        sequence: Int,
        ending: Bool = false
    ) -> (outcome: String, events: [NewPumpEvent])? {
        guard let pending = state.unconfirmedTempBasal else {
            return nil
        }

        let unconfirmed = pending.snapshot
        let sentAt = unconfirmed.sentAt ?? pending.startDate
        guard RecordSyncer.steps(record.rate) == RecordSyncer.steps(pending.value),
              abs(unansweredStartOffset(of: unconfirmed, sentAt: sentAt, patchTime: record.startTime)) <= Self.recordMatchWindow,
              unconfirmed.priorSegmentStart.map({ record.startTime >= $0 }) ?? true,
              unconfirmed.laterSegmentStart.map({ record.startTime < $0 }) ?? true
        else {
            return nil
        }

        let span = unansweredSpan(of: unconfirmed, sentAt: sentAt, patchTime: record.startTime, notAfter: now(), lasting: record.duration)
        let start = span.start
        let tempBasalDose = UnfinalizedDose(
            tempRate: pending.value,
            duration: pending.estimatedEndDate.timeIntervalSince(pending.startDate),
            insulinType: pending.insulinType,
            automatic: pending.automatic,
            startDate: start
        )
        tempBasalDose.doseId = pending.doseId
        tempBasalDose.noteCommand(sentAt: sentAt, uptime: nil, sequence: unconfirmed.sequenceAtSend ?? 0)
        if let writtenAt = unconfirmed.writtenAt {
            tempBasalDose.noteWritten(at: writtenAt, uptime: nil)
        }
        tempBasalDose.setPumpStartTime(record.startTime)

        let utcOffset = state.patchUTCOffset ?? TimeInterval(TimeZone.current.secondsFromGMT())
        if unconfirmed.recordMatchDisabled || Self.isPatchMidnight(record.endTime, utcOffset: utcOffset) {
            return runSplitUnconfirmedTempBasal(pending, as: tempBasalDose, shownBy: record, sequence: sequence, endedBy: ending ? now() : nil)
        }

        let endDate = span.end
        tempBasalDose.finish(endDate >= tempBasalDose.estimatedEndDate ? .completed : .cancelled, endedAt: endDate, at: now())
        state.unconfirmedTempBasal = nil

        log.info(
            "Record \(sequence) is the temp basal of \(pending.value) U/h whose command went unanswered: it ran " +
                "\(String(format: "%.1f", record.duration / 60)) min from \(record.startTime), delivered \(record.delivered) U"
        )
        let events = finalize(tempBasalDose, deliveredUnits: record.delivered, endDate: endDate, .byRecord).map { [$0] } ?? []
        if span.compressed {
            warnNotCounted(
                tempBasalDose,
                because: "fitted into \(Int(endDate.timeIntervalSince(start))) s before a basal dose the host has, after running " +
                    "\(Int(record.duration)) s"
            )
        } else {
            warnIfBehindWhatIsFinal(tempBasalDose)
        }
        return ("finalized unconfirmed temp basal \(start)", events)
    }

    private func warnIfBehindWhatIsFinal(_ dose: UnfinalizedDose) {
        guard let watermark = state.loopWatermark, dose.startDate < watermark else {
            return
        }
        warnNotCounted(dose, because: "starting before Loop's watermark, \(watermark)")
    }

    private func warnNotCounted(_ dose: UnfinalizedDose, because reason: String) {
        log.error(
            "The temp basal of \(dose.value) U/h whose command went unanswered, from \(dose.startDate), is reported only now, " +
                "\(reason): the host may not count it"
        )
        let key = UncertainDelivery.DoseKey(dose)
        state.mutateUncertainDeliveries { deliveries in
            for index in deliveries.indices where deliveries[index].kind == .tempBasal && deliveries[index].isOf(key) {
                deliveries[index].outcome = .notCounted
            }
        }
        pumpDelegate.notify { delegate in
            await delegate?.pumpManager(self, didError: .uncertainDelivery)
        }
    }

    private func runSplitUnconfirmedTempBasal(
        _ pending: UnfinalizedDose,
        as tempBasalDose: UnfinalizedDose,
        shownBy record: BasalRecord,
        sequence: Int,
        endedBy latest: Date? = nil
    ) -> (outcome: String, events: [NewPumpEvent]) {
        tempBasalDose.disableRecordMatch()
        tempBasalDose.markFirstSegmentUncertain()
        let nextStart = reportedBasalDoses.filter { $0.startDate > tempBasalDose.startDate }.map(\.startDate).min()
        let end = [unconfirmedTempBasalEnd(pending), latest, nextStart].compactMap { $0 }.min() ?? unconfirmedTempBasalEnd(pending)
        state.unconfirmedTempBasal = nil

        log.warning(
            "Record \(sequence) is a part of the temp basal of \(pending.value) U/h whose command went unanswered, from " +
                "\(record.startTime) to \(record.endTime) where the patch split it: it ran - reported from " +
                "\(tempBasalDose.startDate) on, finalized from our estimate, not from its records"
        )

        var events: [NewPumpEvent]
        if end <= now() {
            tempBasalDose.finish(end >= tempBasalDose.estimatedEndDate ? .completed : .cancelled, endedAt: end, at: now())
            events = estimateFinal(tempBasalDose, because: "only a part of it has a record").map { [$0] } ?? []
            warnIfBehindWhatIsFinal(tempBasalDose)
        } else {
            events = endTempBasalFromEstimate(
                endedAt: tempBasalDose.startDate,
                because: "the temp basal whose command went unanswered replaced it"
            )
            events.append(NewPumpEvent.tempBasal(dose: tempBasalDose.toDoseEntry(isMutable: true)))
            state.basalDose = tempBasalDose
            state.basalState = .tempBasal
        }

        state.lastSync = Date.now
        return ("part of split unconfirmed temp basal \(tempBasalDose.startDate)", events)
    }

    private func unansweredStartOffset(of unconfirmed: UnfinalizedDose.State, sentAt: Date, patchTime: Date) -> TimeInterval {
        guard let basalBefore = unconfirmed.basalBefore, let onPatch = unconfirmed.basalBeforeOnPatch else {
            return patchTime.timeIntervalSince(sentAt.addingTimeInterval(state.patchClockSkew))
        }
        return patchTime.timeIntervalSince(onPatch) - sentAt.timeIntervalSince(basalBefore)
    }

    private func unansweredStart(of unconfirmed: UnfinalizedDose.State, sentAt: Date, patchTime: Date, notAfter: Date) -> Date {
        unansweredSpan(of: unconfirmed, sentAt: sentAt, patchTime: patchTime, notAfter: notAfter, lasting: 0).start
    }

    private func unansweredSpan(
        of unconfirmed: UnfinalizedDose.State,
        sentAt: Date,
        patchTime: Date,
        notAfter: Date,
        lasting duration: TimeInterval
    ) -> (start: Date, end: Date, compressed: Bool) {
        let floor = unansweredStartFloor(of: unconfirmed, sentAt: sentAt)
        var start: Date
        if let basalBefore = unconfirmed.basalBefore, let onPatch = unconfirmed.basalBeforeOnPatch {
            start = max(min(basalBefore.addingTimeInterval(patchTime.timeIntervalSince(onPatch)), notAfter), floor)
        } else {
            start = patchTimeOnOurClock(patchTime, notBefore: floor, notAfter: notAfter)
        }

        guard let later = reportedBasalDoses.filter({ $0.startDate > floor }).map(\.startDate).min(),
              start.addingTimeInterval(duration) > later
        else {
            return (start, start.addingTimeInterval(duration), false)
        }

        guard duration >= Self.shortestComputedDuration else {
            start = max(floor, min(start, later.addingTimeInterval(-Self.afterFinal)))
            return (start, start, false)
        }
        let room = later.timeIntervalSince(floor)
        guard room < duration else {
            return (later.addingTimeInterval(-duration), later, false)
        }
        guard duration - room > Self.patchEndTolerance else {
            return (floor, later, false)
        }
        return (floor, later, true)
    }

    private func unansweredStartFloor(of unconfirmed: UnfinalizedDose.State, sentAt: Date) -> Date {
        let floor = sentAt.addingTimeInterval(-Self.unansweredStartSlack)
        if let basalBefore = unconfirmed.basalBefore {
            return max(floor, basalBefore.addingTimeInterval(Self.afterFinal))
        }
        let running = state.basalDose
        guard running.type != .tempBasal, !state.basalDoseIsPlaceholder, running.startDate <= sentAt else {
            return floor
        }
        return max(floor, running.startDate.addingTimeInterval(Self.afterFinal))
    }
}
