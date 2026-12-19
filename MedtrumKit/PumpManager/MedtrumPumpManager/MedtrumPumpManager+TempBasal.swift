import LoopKit

public extension MedtrumPumpManager {
    func enactTempBasal(
        decisionId: UUID? = nil,
        unitsPerHour: Double,
        for duration: TimeInterval,
        completion: @escaping (LoopKit.PumpManagerError?) -> Void
    ) {
        enactTempBasal(decisionId: decisionId, unitsPerHour: unitsPerHour, duration: duration, automatic: true, completion: completion)
    }

    func enactTempBasal(
        decisionId: UUID? = nil,
        unitsPerHour: Double,
        duration: TimeInterval,
        automatic: Bool,
        completion: @escaping (LoopKit.PumpManagerError?) -> Void
    ) {
        let requested = unitsPerHour
        let unitsPerHour = roundToSupportedBasalRate(unitsPerHour: requested)
        if requested > (supportedBasalRates.last ?? 0) + Self.stepNoise {
            log.warning("Temp basal \(requested) U/h is above the patch's maximum: sending \(unitsPerHour) U/h")
        } else if unitsPerHour != requested {
            log.info("Temp basal \(requested) U/h is not on the patch's steps: sending \(unitsPerHour) U/h")
        }
        log.info("Setting temp basal at \(unitsPerHour)U/hr for \(duration)s")

        guard state.bolusState == .noBolus else {
            log.error("Pump is in bolus state...")
            completion(.deviceState(MedtrumConnectError.isBolussing))
            return
        }

        guard state.basalState != .suspended else {
            log.error("Pump is suspended...")
            completion(.deviceState(MedtrumConnectError.isSuspended))
            return
        }

        ensureConnectedAndActive { error in
            if let error = error {
                self.log.error("Failed to connect: \(error.localizedDescription)")
                completion(error.pumpManagerError)
                return
            }

            guard self.state.bolusState == .noBolus else {
                self.log.error("Pump is in bolus state...")
                completion(.deviceState(MedtrumConnectError.isBolussing))
                return
            }

            let haltsBefore = self.haltsSeen.value

            guard self.state.basalState != .suspended else {
                self.log.error("Pump is suspended...")
                completion(.deviceState(MedtrumConnectError.isSuspended))
                return
            }

            var cancelledAt: Date?
            var cancelSentAt: Date?
            var cancelAnswer: CancelTempBasalPacketResponse?

            defer {
                self.doseReportLock.withLock {
                    self.tempBasalCancelInFlight = nil
                    self.scheduleSetAsideForTheCancel = nil
                }
            }

            var handOverDeadline: DispatchTime?
            if self.state.basalState == .tempBasal, duration >= .ulpOfOne {
                let deadline = DispatchTime.now() + self.dosingHandOverTimeout
                guard self.handOverState(until: deadline) else {
                    self.log.warning(
                        "The host did not take the state within \(Int(self.dosingHandOverTimeout)) s: the temp basal of " +
                            "\(unitsPerHour) U/h is not set, it fails - nothing sent, the temp basal running runs on"
                    )
                    completion(.deviceState(MedtrumConnectError.stateNotSaved(tempBasalCancelled: false)))
                    return
                }
                handOverDeadline = deadline

                guard !self.doseReportLock.withLock({ self.haltedSince(haltsBefore) }) else {
                    self.log.error(
                        "The patch showed a halt as the command waited for the host: the temp basal of \(unitsPerHour) " +
                            "U/h is not set, it fails - nothing sent"
                    )
                    completion(.deviceState(MedtrumConnectError.isSuspended))
                    return
                }
            }

            var cancelling: UnfinalizedDose?

            if self.state.basalState == .tempBasal {
                cancelling = self.state.basalDose
                self.doseReportLock.withLock { self.tempBasalCancelInFlight = cancelling }

                let sentAt = self.now()
                cancelSentAt = sentAt
                let cancelResult = self.link.write(CancelTempBasalPacket())
                if case let .failure(error) = cancelResult {
                    let outcome = MedtrumCommandOutcome(error)
                    self.log.error("Failed to cancel temp basal (\(outcome)): \(error.localizedDescription)")
                    if outcome == .unknown {
                        self.noteUnansweredCancel(sentAt: sentAt)
                    }
                    self.takeScheduleSetAsideForTheCancel()
                    completion(outcome == .unknown ? .uncertainDelivery : .communication(error))
                    return
                }
                cancelledAt = self.now()

                if case let .success(data) = cancelResult, let response = data as? CancelTempBasalPacketResponse {
                    self.adoptRecordSequence(response.basalSequence, from: "Cancel temp basal")
                    self.noteAnsweredSegment(startingAt: response.basalStartTime)
                    cancelAnswer = response
                    self.doseReportLock.withLock {
                        self.state.unconfirmedTempBasal?.noteEndRecord(Int(response.basalSequence))
                    }
                }

                self.doseReportLock.withLock {
                    if self.state.basalDose === cancelling {
                        self.state.basalState = .active
                    }
                }
                self.log.info("Cancelled temp basal!")
            }

            if duration < .ulpOfOne {
                let reported = self.reportScheduleUnlessHalted(
                    endedAt: nil,
                    endedBy: cancelAnswer,
                    sentAt: cancelSentAt,
                    cancelled: cancelling,
                    haltsBefore: haltsBefore,
                    before: "completing the cancel"
                )
                if !reported, self.doseReportLock.withLock({ self.state.patchSessionEnded }) {
                    completion(.deviceState(MedtrumConnectError.noActivePatch))
                    return
                }
                guard reported || cancelledAt != nil else {
                    completion(.deviceState(MedtrumConnectError.isSuspended))
                    return
                }

                completion(nil)
                return
            }

            if let cancelAnswer {
                self.readUnconfirmedTempBasalsRecords(through: Int(cancelAnswer.basalSequence))
            } else if cancelledAt == nil {
                self.readUnconfirmedTempBasalsRecords(through: self.state.currentSequenceNumber)
            }
            self.releaseHeldForUnconfirmedRead()

            let sentAt = self.now()
            let sentUptime = self.uptime()
            let sequenceAtSend = self.state.currentSequenceNumber

            let priorSegmentStart = self.doseReportLock.withLock { () -> Date? in
                let priorSegmentStart = self.state.lastSegmentStart
                self.state.pendingTempBasal = PendingTempBasal(
                    unitsPerHour: unitsPerHour,
                    duration: duration,
                    automatic: automatic,
                    sentAt: sentAt,
                    sequenceAtSend: sequenceAtSend,
                    priorSegmentStart: priorSegmentStart,
                    cancelledAt: cancelledAt,
                    cancelSegmentStart: cancelledAt.flatMap { at in
                        cancelAnswer.flatMap {
                            self.cancelSegmentOnPatch(at: at, cancel: $0, cancelSentAt: cancelSentAt, tempBasal: self.state.basalDose)
                        }
                    }
                )
                self.pendingDoseHandedOut = false
                return priorSegmentStart
            }
            let deadline = max(handOverDeadline ?? .now() + self.dosingHandOverTimeout, .now() + Self.stateHandOverTimeout)
            guard self.handOverPendingDose("the temp basal of \(unitsPerHour) U/h", until: deadline, orElse: {
                self.state.pendingTempBasal = nil
            }) else {
                self.log.warning(
                    "The host did not take the state in time, nor read it: the temp basal of \(unitsPerHour) U/h is not " +
                        "written, it fails" + (cancelledAt != nil ? " - the temp basal before was cancelled" : "")
                )
                if let cancelledAt {
                    self.failSetAfterCancel(
                        cancelledAt: cancelledAt,
                        cancelAnswer: cancelAnswer,
                        cancelSentAt: cancelSentAt,
                        cancelled: cancelling,
                        haltsBefore: haltsBefore
                    )
                } else {
                    self.notifyStateDidChange()
                }
                completion(.deviceState(MedtrumConnectError.stateNotSaved(tempBasalCancelled: cancelledAt != nil)))
                return
            }

            let haltedMeanwhile = self.doseReportLock.withLock { () -> Bool in
                guard self.haltedSince(haltsBefore, cancelling: cancelling) else {
                    return false
                }
                self.state.pendingTempBasal = nil
                return true
            }
            if haltedMeanwhile {
                self.log.error(
                    "The patch showed a halt as the command ran: the temp basal of \(unitsPerHour) U/h is not written, it " +
                        "fails" + (cancelledAt != nil ? " - the temp basal before was cancelled" : "")
                )
                if let cancelledAt {
                    self.failSetAfterCancel(
                        cancelledAt: cancelledAt,
                        cancelAnswer: cancelAnswer,
                        cancelSentAt: cancelSentAt,
                        cancelled: cancelling,
                        haltsBefore: haltsBefore
                    )
                } else {
                    self.handOverState(before: "failing the temp basal")
                }
                let sessionEnded = self.doseReportLock.withLock { self.state.patchSessionEnded }
                completion(.deviceState(sessionEnded ? MedtrumConnectError.noActivePatch : MedtrumConnectError.isSuspended))
                return
            }

            let writtenAt = self.now()
            let writtenUptime = self.uptime()
            let packet = SetTempBasalPacket(rate: unitsPerHour, duration: duration)
            let tempBasalResult = self.link.write(packet)
            self.releaseHeldForUnconfirmedRead()
            let outcome = MedtrumCommandOutcome(tempBasalResult)

            if case let .failure(error) = tempBasalResult, outcome != .unknown {
                self.log.error("Failed to set temp basal (\(outcome)): \(error.localizedDescription)")

                if let cancelledAt {
                    self.failSetAfterCancel(
                        cancelledAt: cancelledAt,
                        cancelAnswer: cancelAnswer,
                        cancelSentAt: cancelSentAt,
                        cancelled: cancelling,
                        haltsBefore: haltsBefore
                    )
                } else {
                    self.doseReportLock.withLock { self.state.pendingTempBasal = nil }
                    self.handOverState(before: "failing the temp basal")
                }

                completion(.communication(error))
                return
            }

            var response: SetTempBasalResponse?
            if case let .success(data) = tempBasalResult {
                response = data as? SetTempBasalResponse
            }
            if let response {
                self.adoptRecordSequence(response.basalSequence, from: "Set temp basal")
                self.noteAnsweredSegment(startingAt: response.basalStartTime)
            }

            guard let response, RecordSyncer.isCommandedTempBasal(response, rate: unitsPerHour) else {
                if let response {
                    self.log.error(
                        "Set temp basal answered with a \(response.basalType) segment at \(response.basalValue) U/h " +
                            "from \(response.basalStartTime), not the temp basal of \(unitsPerHour) U/h we set"
                    )
                }

                let unconfirmed = UnfinalizedDose(
                    tempRate: unitsPerHour,
                    duration: duration,
                    insulinType: self.state.insulinType,
                    automatic: automatic,
                    confirmation: .uncertain,
                    startDate: sentAt
                )
                unconfirmed.decisionId = decisionId
                unconfirmed.noteWritten(at: writtenAt, uptime: writtenUptime)
                let kept = self.keepUnconfirmedTempBasal(
                    unconfirmed,
                    sentAt: sentAt,
                    sentUptime: sentUptime,
                    sequenceAtSend: sequenceAtSend,
                    priorSegmentStart: priorSegmentStart,
                    basalBefore: cancelledAt ?? self.reportedBasalStart,
                    basalBeforeOnPatch: cancelledAt.map { at in
                        cancelAnswer.flatMap {
                            self.cancelSegmentOnPatch(at: at, cancel: $0, cancelSentAt: cancelSentAt, tempBasal: self.state.basalDose)
                        }
                    } ?? self.reportedBasalPatchStart
                )

                guard kept else {
                    completion(.deviceState(MedtrumConnectError.noActivePatch))
                    return
                }
                if let cancelledAt, self.state.basalDose.type == .tempBasal {
                    self.reportScheduledBasal(
                        tempBasalEndedAt: cancelledAt,
                        endedBy: cancelAnswer,
                        sentAt: cancelSentAt,
                        readsRecords: outcome != .unknown
                    )
                }

                completion(.uncertainDelivery)
                return
            }

            self.log.info("Set temp basal!")

            let tempBasalDose = UnfinalizedDose(
                tempRate: unitsPerHour,
                duration: duration,
                insulinType: self.state.insulinType,
                automatic: automatic,
                startDate: max(self.now(), Self.earliestAfter(self.state.basalDose))
            )
            tempBasalDose.decisionId = decisionId
            tempBasalDose.noteCommand(sentAt: sentAt, uptime: sentUptime, sequence: sequenceAtSend)
            tempBasalDose.noteWritten(at: writtenAt, uptime: writtenUptime)

            tempBasalDose.setPumpStartTime(response.basalStartTime)
            let skew = response.basalStartTime.timeIntervalSince(tempBasalDose.startDate)
            self.log.info("Temp basal patch start \(response.basalStartTime) (skew \(String(format: "%+.1f", skew))s)")

            let replaced = self.replaceRunningBasal(endedBy: cancelAnswer, sentAt: cancelSentAt) {
                self.state.basalState = .tempBasal
                self.state.lastSync = Date.now
                return (tempBasalDose, NewPumpEvent.tempBasal(dose: tempBasalDose.toDoseEntry(isMutable: true)))
            }
            self.notifyStateDidChange()
            guard replaced else {
                completion(.deviceState(MedtrumConnectError.noActivePatch))
                return
            }
            self.requestStatusAfterHalt(seenSince: haltsBefore)

            completion(nil)
        }
    }

    private func requestStatusAfterHalt(seenSince haltsBefore: Int) {
        guard haltsSeen.value != haltsBefore else {
            return
        }
        let running = state.basalDose
        guard running.type == .tempBasal, !running.isFinished else {
            return
        }
        let statusesBefore = statusesHandled.value
        log.info("The patch showed a halt during the command, the temp basal of \(running.startDate) reported running: asking for its status")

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
            guard self.statusesHandled.value == statusesBefore else {
                self.log.info("A status arrived since the halt: not asking for another")
                return
            }

            guard let result = self.betweenCommands({ self.link.write(SynchronizePacket()) }) else {
                return
            }
            guard case let .success(data) = result, let response = data as? SynchronizePacketResponse else {
                self.log.warning("The status asked for after the halt did not come: the next one tells")
                return
            }
            self.handleStatus(response, duringReconnect: false, fullSync: true)
            self.notifyStateDidChange()
        }
    }

    internal func haltedSince(_ haltsBefore: Int, cancelling: UnfinalizedDose? = nil) -> Bool {
        haltsSeen.value != haltsBefore || state.basalState == .suspended || state.basalDose.type == .suspend ||
            cancelling.map { state.basalDose !== $0 } == true
    }

    internal func noteStatusHandled(halted: Bool) {
        statusesHandled.mutate { $0 += 1 }
        if halted {
            haltsSeen.mutate { $0 += 1 }
        }
    }

    @discardableResult private func reportScheduledBasal(
        tempBasalEndedAt: Date? = nil,
        endedBy cancel: CancelTempBasalPacketResponse? = nil,
        sentAt cancelSentAt: Date? = nil,
        readsRecords: Bool = true,
        unless notReported: (() -> Bool)? = nil
    ) -> Bool {
        let tempBasalEndedAt = tempBasalEndedAt ?? now()
        var reported = false
        replaceRunningBasal(endedBy: cancel, sentAt: cancelSentAt, readsRecords: readsRecords) {
            if let notReported, notReported() {
                state.pendingTempBasal = nil
                return nil
            }
            reported = true
            let basalDose = UnfinalizedDose(
                basalRate: state.currentBaseBasalRate,
                insulinType: state.insulinType,
                startDate: tempBasalEndedAt
            )
            if let cancel,
               let onPatch = cancelSegmentOnPatch(
                   at: basalDose.startDate,
                   cancel: cancel,
                   cancelSentAt: cancelSentAt,
                   tempBasal: state.basalDose
               )
            {
                basalDose.setPumpStartTime(onPatch)
            }
            state.lastSync = Date.now
            return (basalDose, NewPumpEvent.basal(dose: basalDose.toDoseEntry()))
        }
        notifyStateDidChange()
        return reported
    }

    private func failSetAfterCancel(
        cancelledAt: Date,
        cancelAnswer: CancelTempBasalPacketResponse?,
        cancelSentAt: Date?,
        cancelled: UnfinalizedDose?,
        haltsBefore: Int
    ) {
        reportScheduleUnlessHalted(
            endedAt: cancelledAt,
            endedBy: cancelAnswer,
            sentAt: cancelSentAt,
            cancelled: cancelled,
            haltsBefore: haltsBefore,
            before: "failing the temp basal"
        )
    }

    @discardableResult private func reportScheduleUnlessHalted(
        endedAt: Date?,
        endedBy cancelAnswer: CancelTempBasalPacketResponse?,
        sentAt cancelSentAt: Date?,
        cancelled: UnfinalizedDose?,
        haltsBefore: Int,
        before action: String
    ) -> Bool {
        let halted = { self.haltedSince(haltsBefore, cancelling: cancelled) }
        if !doseReportLock.withLock(halted),
           reportScheduledBasal(tempBasalEndedAt: endedAt, endedBy: cancelAnswer, sentAt: cancelSentAt, unless: halted)
        {
            return true
        }
        log.warning(
            "A status showed the patch halted, or ended the temp basal cancelled, while the command ran: the scheduled " +
                "basal is not reported from the cancel - the status tells"
        )
        doseReportLock.withLock { state.pendingTempBasal = nil }
        handOverState(before: action)
        requestStatusAfterHalt(seenSince: haltsBefore)
        return false
    }

    @discardableResult internal func replaceRunningBasal(
        endedBy cancel: CancelTempBasalPacketResponse? = nil,
        sentAt cancelSentAt: Date? = nil,
        lastRecord: Int? = nil,
        readsRecords: Bool = true,
        _ change: () -> (dose: UnfinalizedDose, event: NewPumpEvent)?
    ) -> Bool {
        var sessionEnded = false
        let endedOpen = doseReportLock.withLock { () -> Bool in
            guard !state.patchSessionEnded else {
                log.warning("The patch session ended while the command was out: its change of the basal is not reported")
                state.pendingTempBasal = nil
                sessionEnded = true
                return false
            }
            guard let next = change() else {
                return false
            }

            let running = state.basalDose
            if let pending = pendingTempBasalEndStorage, running.type != .tempBasal || running.isFinished {
                hold(next, after: pending)
                state.basalDose = next.dose
                state.pendingTempBasal = nil
                return false
            }

            if running.type != .tempBasal || running.isFinished, holdWithHeldSuspend(next.dose) {
                state.basalDose = next.dose
                state.pendingTempBasal = nil
                return false
            }

            let stoppedAt = running.type == .tempBasal ? cancel.flatMap { cancel in
                cancelSentAt.flatMap { stopBeforeCancel(of: running, patchEnd: cancel.basalStartTime, cancelSentAt: $0) }
            } : nil
            let stoppedBefore = stoppedAt != nil

            if next.dose.type == .tempBasal, running.type == .tempBasal, !running.isFinished,
               next.dose.startDate <= running.estimatedEndDate, !stoppedBefore
            {
                endOpen(running, at: next.dose.startDate, patchEnd: cancel?.basalStartTime, lastRecord: cancel.map { Int($0.basalSequence) })
                state.basalDose = next.dose
                state.pendingTempBasal = nil
                let finals = settleOpenTempBasalEnds()
                let open = openTempBasalEnds.compactMap { NewPumpEvent.finishedDose($0, entry: $0.toDoseEntry(isMutable: true)) }
                emitPumpEvents(finals + open + [next.event])
                return true
            }

            let ending = beginTempBasalEnd(
                endedAt: stoppedAt ?? next.dose.startDate,
                patchEnd: cancel?.basalStartTime,
                lastRecord: readsRecords ? cancel.map { Int($0.basalSequence) } ?? lastRecord : nil,
                readsOpenEnds: readsRecords,
                then: next
            )
            state.basalDose = next.dose
            state.pendingTempBasal = nil
            if !ending {
                keepUntilStored(next.dose)
                emitPumpEvents([next.event])
            }
            return false
        }

        if sessionEnded {
            handOverState(before: "failing the command")
            return false
        }

        if endedOpen {
            readOpenTempBasalEndsSoon()
            return true
        }

        guard let ending = pendingTempBasalEnd else {
            if let record = lastRecordOfOpenTempBasalEnds, record > state.syncedSequenceNumber {
                readOpenTempBasalEndsSoon()
            }
            return true
        }

        var handedOver = false
        if readsRecords, ending.awaitsRecord {
            handOverState(before: "asking for the status that names the records")
            handedOver = true
            askForTheRecordOfTheWaitingEnd()
        }

        if !handedOver, RecordSyncer.wouldRead(ending, pumpManager: self) {
            handOverState(before: "reading the records")
        }
        RecordSyncer.finishTempBasalEnd(
            pumpManager: self,
            inCommandUntil: now().addingTimeInterval(Self.tempBasalEndReadBudget)
        )
        return true
    }

    func syncBasalRateSchedule(
        items: [LoopKit.RepeatingScheduleValue<Double>],
        completion: @escaping (Result<LoopKit.BasalRateSchedule, any Error>) -> Void
    ) {
        log.info("Sync-ing basal schedule...")
        guard let basalSchedule = DailyValueSchedule<Double>(dailyItems: items) else {
            completion(.failure(NSError(domain: "Basal schedule is empty...", code: -1)))
            return
        }

        if state.patchSessionEnded {
            guard !mayRunWithNoSession else {
                log.warning("No patch session runs, but a patch is running or was activated: the basal schedule is not kept")
                completion(.failure(MedtrumConnectError.noActivePatch))
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                var stored = false
                var running = false
                let locked = self.withCommandLock(waits: false) {
                    guard self.state.patchSessionEnded else {
                        return
                    }
                    guard !self.mayRunWithNoSession else {
                        running = true
                        return
                    }
                    self.state.basalSchedule = BasalSchedule(entries: items)
                    stored = true
                }
                guard locked else {
                    completion(.failure(MedtrumConnectError.failedToConnectToDevice))
                    return
                }
                guard !running else {
                    self.log.warning("No patch session runs, but a patch is running or was activated: the basal schedule is not kept")
                    completion(.failure(MedtrumConnectError.noActivePatch))
                    return
                }
                guard stored else {
                    self.syncBasalRateSchedule(items: items, completion: completion)
                    return
                }
                self.log.info("No patch session runs: the basal schedule is kept for the next patch's activation")
                self.notifyStateDidChange()
                completion(.success(basalSchedule))
            }
            return
        }

        ensureConnectedAndActive { error in
            if let error = error {
                self.log.error("Failed to connect: \(error.localizedDescription)")
                completion(.failure(error))
                return
            }

            let schedule = BasalSchedule(entries: items)
            let packet = SetBasalProfilePacket(basalProfile: schedule.toData())
            let result = self.link.write(packet)

            if case let .failure(error) = result {
                self.log.error("Failed to sync basal schedule: \(error.localizedDescription)")
                if MedtrumCommandOutcome(error) == .unknown, self.disableRecordMatchOfRunningTempBasal(unanswered: true) {
                    self.notifyStateDidChange()
                }
                completion(.failure(error))
                return
            }

            self.disableRecordMatchOfRunningTempBasal()

            self.state.basalSchedule = schedule
            self.state.lastSync = Date.now
            self.notifyStateDidChange()

            self.log.info("Basal schedule sync complete!")

            completion(.success(basalSchedule))
        }
    }

    private var mayRunWithNoSession: Bool {
        state.pumpState.isRunning || doseReportLock.withLock { state.activationSentAt != nil }
    }

    @discardableResult private func disableRecordMatchOfRunningTempBasal(unanswered: Bool = false) -> Bool {
        doseReportLock.withLock { () -> Bool in
            let candidates = [state.basalDose, state.unconfirmedTempBasal].compactMap { $0 }
            var applied = false

            for tempBasal in candidates where tempBasal.type == .tempBasal && tempBasal.disableRecordMatch() {
                applied = true
                log.warning(
                    "Basal profile \(unanswered ? "sent unanswered" : "set") during the temp basal of " +
                        "\(tempBasal.startDate)\(tempBasal === state.unconfirmedTempBasal ? ", whose command went unanswered" : ""), " +
                        "the patch \(unanswered ? "may have split" : "split") it into segments: it will be finalized " +
                        "from our estimate, its rate × duration, not from its records"
                )
            }

            return applied
        }
    }

    func syncDeliveryLimits(
        limits: LoopKit.DeliveryLimits,
        completion: @escaping (Result<LoopKit.DeliveryLimits, any Error>) -> Void
    ) {
        log.warning("Skipping sync delivery limits (not supported by Medtrum)")
        completion(.success(limits))
    }
}
