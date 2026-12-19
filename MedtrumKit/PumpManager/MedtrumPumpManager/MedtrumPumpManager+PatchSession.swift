import LoopKit

public extension MedtrumPumpManager {
    func primePatch(_ completion: @escaping (MedtrumPrimePatchResult) -> Void) {
        log.info("Start priming patch...")

        if state.pumpSN.isEmpty {
            log.warning("No pump base known yet...")
            completion(.failure(error: .noKnownPumpBase))
            return
        }

        if state.sessionToken.isEmpty {
            log.debug("Refreshing session token...")

            state.sessionToken = Crypto.genSessionToken()
            notifyStateDidChange()
        }

        link.ensureConnected { error in
            if let error = error {
                self.log.error("Failed to connect to pump: \(error)")
                completion(.failure(error: .connectionFailure(reason: error.errorDescription ?? "EMPTY")))
                return
            }

            guard self.lockCommandLock() else {
                completion(.failure(error: .connectionFailure(reason: "another operation held the patch")))
                return
            }
            defer { self.commandLock.unlock() }

            guard !self.state.pumpState.isTerminated else {
                self.log.error("Cannot prime, patch session is over: \(self.state.pumpState.description)")
                completion(.failure(error: .patchNotPrimeable(state: self.state.pumpState)))
                return
            }

            guard self.state.pumpState.isBeforePriming else {
                self.log.info("Patch is already priming or primed!")
                completion(.success)
                return
            }

            guard self.state.pumpState == .filled else {
                self.log.warning("Patch is not filled yet, refusing to prime. State: \(self.state.pumpState)")
                completion(.failure(error: .patchNotFilled(state: self.state.pumpState)))
                return
            }

            let markerCleared = self.doseReportLock.withLock { () -> Bool in
                guard self.state.activationSentAt != nil else {
                    return false
                }
                self.state.activationSentAt = nil
                return true
            }
            if markerCleared {
                self.log.info("Priming a patch: the activation sent before is done with")
                self.notifyStateDidChange()
            }

            let primeResult = self.link.write(PrimePacket())
            if case let .failure(error) = primeResult {
                self.log.error("Failed to start priming pump: \(error)")
                completion(.failure(error: .unknownError(reason: error)))
                return
            }

            self.log.info("Priming has started!")
            completion(.success)
        }
    }

    func activatePatch(_ completion: @escaping (MedtrumActivatePatchResult) -> Void) {
        log.info("Activate patch pump...")

        link.ensureConnected { error in
            if let error = error {
                self.log.error("Failed to connect to pump: \(error)")
                completion(.failure(error: .connectionFailure(reason: error.errorDescription ?? "EMPTY")))
                return
            }

            guard self.lockCommandLock() else {
                completion(.failure(error: .connectionFailure(reason: "another operation held the patch")))
                return
            }
            defer { self.commandLock.unlock() }

            guard !self.state.pumpState.isTerminated else {
                self.log.error("Cannot activate, patch session is over: \(self.state.pumpState.description)")
                completion(.failure(error: .patchNotActivatable(state: self.state.pumpState)))
                return
            }

            guard !self.state.pumpState.isRunning else {
                if self.state.patchSessionEnded {
                    self.log.warning("Patch already activated, but its session was not started - starting it")
                    self.startSessionOfActivatedPatch()
                }

                self.log.info("Patch already activated!")
                completion(.success)
                return
            }

            StateSyncer.syncTime(pumpManager: self)

            let packet = ActivatePacket(
                expirationTimer: self.state.expiryMode.timer,
                alarmSetting: self.state.alarmSetting,
                hourlyMaxInsulin: self.state.maxHourlyInsulin,
                dailyMaxInsulin: self.state.maxDailyInsulin,
                currentTDD: 0,
                basalProfile: self.state.basalSchedule.toData()
            )
            self.doseReportLock.withLock {
                self.state.activationSentAt = Date.now
            }
            self.handOverState(before: "activating the patch")
            let result = self.link.write(packet)
            switch result {
            case let .failure(error):
                self.log.error("Failed to activate pump: \(error)")
                if MedtrumCommandOutcome(error) != .unknown {
                    self.doseReportLock.withLock {
                        self.state.activationSentAt = nil
                    }
                    self.notifyStateDidChange()
                }
                completion(.failure(error: .unknownError(reason: error.localizedDescription)))
                return

            case let .success(data):
                guard let data = data as? ActivatePacketResponse else {
                    self.log.error("Failed to parse response...")
                    completion(.failure(error: .unknownError(reason: "Failed to parse response...")))
                    return
                }

                let start = Date.now
                self.startPatchSession(patchId: data.patchId, at: start, activatedAt: start, isDelivering: true)

                self.log.info("Patch activated!")
                completion(.success)
                return
            }
        }
    }

    private func startSessionOfActivatedPatch() {
        let start = Date.now
        var syncedStart: Date?
        if let syncedActivation = state.patchActivatedAt,
           let deactivatedAt = state.previousPatch?.deactivatedAt,
           syncedActivation > deactivatedAt, syncedActivation <= start
        {
            syncedStart = syncedActivation
        }
        let activatedAt = syncedStart ?? start
        let previousId = state.previousPatch.flatMap { $0.patchId.isEmpty ? nil : $0.patchId.toUInt64() & 0xFFFF }
        let namedId = state.patchId.isEmpty || state.patchId.toUInt64() & 0xFFFF == previousId ? Data() : state.patchId
        startPatchSession(
            patchId: namedId,
            at: start,
            activatedAt: activatedAt,
            isDelivering: state.pumpState.isDelivering,
            deliveringSince: syncedStart
        )
    }

    internal func startSessionOfActivatedPatchSoon() {
        tempBasalEndQueue.async { [weak self] in
            guard let self, !self.backgroundReadsStopped.value else {
                return
            }
            self.withCommandLock(waits: false) {
                self.doseReportLock.withLock {
                    guard self.state.activationSentAt != nil, self.state.isActivatedWithNoSession else {
                        return
                    }
                    self.log.warning(
                        "The patch shows itself running since the activation went out, its answer lost: starting its session"
                    )
                    self.startSessionOfActivatedPatch()
                }
            }
        }
    }

    func deactivatePatch(_ completion: @escaping (MedtrumDeactivatePatchResult) -> Void) {
        log.info("Deactivate patch pump...")

        let hadActivePatch = !state.pumpState.isSetup
        let sessionEndedWhileConnecting = { hadActivePatch && self.state.pumpState.isSetup }

        link.ensureConnected { error in
            if sessionEndedWhileConnecting() {
                self.log.info("Patch session already ended while connecting, nothing left to deactivate")
                completion(.success)
                return
            }

            if let error = error {
                self.log.error("Failed to connect to pump: \(error)")
                completion(.failure(error: .connectionFailure))
                return
            }

            guard self.lockCommandLock() else {
                completion(.failure(error: .connectionFailure))
                return
            }
            defer { self.commandLock.unlock() }

            if sessionEndedWhileConnecting() {
                self.log.info("Patch session ended while waiting to deactivate, nothing left to deactivate")
                completion(.success)
                return
            }

            self.askForTheRecordOfTheWaitingEnd()
            if sessionEndedWhileConnecting() {
                self.log.info("Patch session ended with the status asked for, nothing left to deactivate")
                completion(.success)
                return
            }

            self.isDeactivatingPatch = true
            defer { self.isDeactivatingPatch = false }

            RecordSyncer.syncRecords(pumpManager: self, trigger: .beforeStop)

            let result = self.link.write(StopPatchPacket())
            if case let .failure(error) = result {
                self.log.error("Failed to deactivate pump: \(error)")
                completion(.failure(error: .unknownError(reason: error.localizedDescription)))
                return
            }

            self.endPatchSession(deliveryStoppedAt: Date.now, statusIsCurrent: true, disconnect: false)

            self.log.info("Patch deactivated")
            completion(.success)

            self.link.disconnect(force: true)
        }
    }

    func forceDeactivatePatch() {
        log.info("Force deactivating patch...")
        endPatchSession(deliveryStoppedAt: Date.now, statusIsCurrent: false, forced: true)
    }

    func handleBaseReset(deliveryStoppedAt: Date) {
        log.error("Pump base has reset, patch session is lost - delivery stopped at \(deliveryStoppedAt)")

        let wasRunning = state.pumpState.isRunning

        endPatchSession(deliveryStoppedAt: deliveryStoppedAt, statusIsCurrent: false)

        if wasRunning {
            emitAlert(alertType: .baseResetNotification)
        }
    }

    private func startPatchSession(patchId: Data, at start: Date, activatedAt: Date, isDelivering: Bool, deliveringSince: Date? = nil) {
        if state.expiryMode == .default {
            let elapsed = start.timeIntervalSince(activatedAt)
            let delay = max(0, state.notificationAfterActivation - elapsed)
            emitAlert(alertType: .patchExpiredNotification(after: delay, sinceActivation: max(0, elapsed)), retractingFirst: true)
        }

        doseReportLock.withLock {
            let sessionWasEnded = state.patchSessionEnded
            var events: [NewPumpEvent] = []
            if !sessionWasEnded {
                log.warning("Previous patch session was not ended, ending its delivery at activation")
                releaseHeldForTheSessionEnd()
                events.append(contentsOf: finalizedTempBasal(endedAt: start))
                events.append(contentsOf: finalizeInterruptedBolus())
                retractBolusStallAlerts(because: "a new patch was activated")
                events.append(contentsOf: finalizeAllAwaitingDoses(because: "a new patch was activated"))
            } else {
                events.append(contentsOf: finalizeBolusesLeftByTheEndedSession())
            }
            dropUnconfirmedTempBasal(because: "a new patch was activated")
            if let pending = state.pendingTempBasal {
                log.warning("The temp basal of \(pending.unitsPerHour) U/h sent at \(pending.sentAt) was pending: the previous patch's, dropped")
                state.pendingTempBasal = nil
            }

            var resumeStart = start
            if isDelivering, state.basalDose.type == .suspend {
                let floor = Self.earliestResume(after: state.basalDose.startDate)
                resumeStart = max(deliveringSince.map { patchTimeOnOurClock($0, notBefore: floor, notAfter: start) } ?? start, floor)
            }
            var replacedAt = start
            if let deliveringSince {
                let ended = max(
                    state.previousPatch?.deactivatedAt ?? .distantPast,
                    state.basalDose.type == .suspend ? state.basalDose.startDate : .distantPast
                )
                replacedAt = patchTimeOnOurClock(deliveringSince, notBefore: min(ended, start), notAfter: start)
            }
            if isDelivering { replacedAt = min(replacedAt, resumeStart) }
            events.append(NewPumpEvent.replacedPump(date: replacedAt))
            if isDelivering {
                let resumeDose = UnfinalizedDose(resumeStartTime: resumeStart, insulinType: state.insulinType)
                if state.basalDose.type == .suspend {
                    events.append(NewPumpEvent.resume(dose: resumeDose.toDoseEntry()))
                    state.basalDose = resumeDose
                    keepUntilStored(resumeDose)
                } else if !sessionWasEnded {
                    let basalDose = UnfinalizedDose(
                        basalRate: state.currentBaseBasalRate,
                        insulinType: state.insulinType,
                        startDate: start
                    )
                    events.append(NewPumpEvent.basal(dose: basalDose.toDoseEntry()))
                    state.basalDose = basalDose
                } else if state.basalDose.type != .tempBasal {
                    state.basalDose = resumeDose
                    state.basalDoseIsPlaceholder = true
                }

                state.basalState = state.basalDose.type == .tempBasal ? .tempBasal : .active
            } else {
                state.basalState = .suspended
            }

            state.patchSessionEnded = false
            state.activationSentAt = nil
            state.initialReservoir = nil
            let recordsTakenUp = sessionWasEnded && !patchId.isEmpty && !state.patchId.isEmpty &&
                patchId.toUInt64() & 0xFFFF == state.patchId.toUInt64() & 0xFFFF
            if !recordsTakenUp {
                let replaced = state.patchId
                state.patchId = patchId
                state.resetRecordSequence()
                state.lastSegmentStart = nil
                recordStore.clear()
                pruneRecordHistory(replacing: replaced)
            }
            state.patchActivatedAt = activatedAt
            state.lastSync = Date.now
            if !sessionWasEnded {
                state.settleOrphanedUncertainDeliveries(at: now())
            }
            notifyStateDidChange()

            emitPumpEvents(events)
            for dose in bolusesCountedAtSessionEndUntold {
                warnOfBolusCountedAtSessionEnd(dose)
            }
        }
    }

    internal func finalizeBolusesLeftByTheEndedSession() -> [NewPumpEvent] {
        let left = ([state.bolusDose].compactMap { $0 } + state.awaitingRecord).filter { $0.type == .bolus && !$0.isFinalized }
        if let running = state.bolusDose {
            endBolusStallWatch(
                running,
                delivered: running.deliveredUnits,
                receivedAt: now(),
                receivedUptime: uptime(),
                "its patch session ended",
                endSeen: false
            )
        }
        state.bolusDose = nil
        var events: [NewPumpEvent] = []
        for dose in left {
            log.warning(
                "The bolus of \(dose.value) U sent at \(dose.sentAt.map { "\($0)" } ?? "-") is not final, its session ended: " +
                    "the old patch's - final in full"
            )
            guard let event = finalizeInFullAtSessionEnd(dose) else {
                continue
            }
            warnOfBolusCountedAtSessionEnd(dose)
            events.append(event)
        }
        return events
    }

    private func endPatchSession(deliveryStoppedAt: Date, statusIsCurrent: Bool, forced: Bool = false, disconnect: Bool = true) {
        doseReportLock.lock()
        defer { doseReportLock.unlock() }

        let stoppedAt = max(deliveryStoppedAt, Self.earliestAfter(state.basalDose))

        let hasStopped = state.basalDose.type == .suspend && (state.patchSessionEnded ||
            state.pumpState.isTerminated || state.pumpState.isSetup || (statusIsCurrent && !state.pumpState.isDelivering))

        releaseHeldForTheSessionEnd()

        var events = finalizedTempBasal(endedAt: stoppedAt)
        events.append(contentsOf: finalizeInterruptedBolus(countsInFull: forced))
        retractBolusStallAlerts(because: "the patch session ended")
        events.append(contentsOf: finalizeAllAwaitingDoses(because: "the patch session ended"))
        if !hasStopped {
            var suspendStart = stoppedAt
            if state.basalDose.type == .suspend {
                let suspended = state.basalDose.startDate
                let knownSuspendedUntil = state.pumpState.isDelivering ? suspended :
                    min(state.lastShownNotDeliveringAt ?? suspended, stoppedAt)
                let resumeDose = UnfinalizedDose(
                    resumeStartTime: max(knownSuspendedUntil, Self.earliestResume(after: suspended)),
                    insulinType: state.insulinType
                )
                events.append(NewPumpEvent.resume(dose: resumeDose.toDoseEntry()))
                state.basalDose = resumeDose
                keepUntilStored(resumeDose)
                suspendStart = max(stoppedAt, Self.earliestResume(after: resumeDose.startDate))
            }
            let suspendDose = UnfinalizedDose(suspendStartTime: suspendStart)
            events.append(NewPumpEvent.suspend(dose: suspendDose.toDoseEntry()))
            state.basalDose = suspendDose
            keepUntilStored(suspendDose)
        }
        dropUnconfirmedTempBasal(because: "the patch session ended")

        if !state.patchSessionEnded || (!state.patchId.isEmpty && state.patchId != state.previousPatch?.patchId) {
            state.previousPatch = PreviousPatch(
                patchId: state.patchId,
                lastStateRaw: state.pumpState.rawValue,
                lastSyncAt: state.lastSync,
                battery: state.battery,
                activatedAt: state.patchActivatedAt ?? Date.distantPast,
                deactivatedAt: stoppedAt,
                initialReservoirLevel: state.initialReservoir,
                reservoirLevel: state.reservoir
            )
        }

        retractExpiryAlert()
        state.patchId = Data()
        state.resetRecordSequence()
        state.lastSegmentStart = nil
        recordStore.clear()
        pruneRecordHistory(replacing: Data())
        state.pumpState = .none
        state.backupSessionToken = state.sessionToken
        state.sessionToken = Data()
        state.initialReservoir = nil
        state.patchSessionEnded = true
        state.activationSentAt = nil
        state.lastSync = Date.now
        state.basalState = .suspended
        state.settleOrphanedUncertainDeliveries(at: now())
        notifyStateDidChange()

        emitPumpEvents(events)

        if disconnect {
            link.disconnect(force: true)
        }
    }

    /// After a change of the reminder's time or of the expiry mode: the pending reminder is replaced by one due the set
    /// time after the patch's activation. None in extended mode, without a running patch session, or once that time
    /// has passed.
    func rescheduleExpiryReminder(now: Date = Date()) {
        guard state.expiryMode == .default, !state.patchSessionEnded, let activatedAt = state.patchActivatedAt else {
            retractExpiryAlert()
            return
        }
        let elapsed = max(0, now.timeIntervalSince(activatedAt))
        let delay = state.notificationAfterActivation - elapsed
        guard delay > 0 else {
            retractExpiryAlert()
            return
        }
        emitAlert(alertType: .patchExpiredNotification(after: delay, sinceActivation: elapsed), retractingFirst: true)
    }

    private func retractExpiryAlert() {
        let identifier = MedtrumAlert.patchExpiredNotification(after: 0).alert.identifier
        pumpDelegate.notify { delegate in
            Task {
                await delegate?.retractAlert(identifier: identifier)
            }
        }
    }

    func clearAlert(alertType: AlertType, completion: @escaping (Bool) -> Void) {
        log.info("Clearing alert - alertType: \(alertType.rawValue)")

        ensureConnectedAndActive { error in
            if let error = error {
                self.log.error("Failed to connect to pump: \(error)")
                completion(false)
                return
            }

            let clearAlertResult = self.link.write(ClearAlertPacket(alertType: alertType))
            if case let .failure(error) = clearAlertResult {
                self.log.error("Failed to clear alert: \(error)")
                completion(false)
                return
            }

            let resumeResult = self.link.write(ResumePumpPacket())
            if case let .failure(error) = resumeResult {
                self.log.error("Failed to resume patch: \(error)")
                completion(false)
                return
            }

            self.syncPumpData { _ in
                self.log.info("Alert cleared!")
                completion(true)
            }
        }
    }

    func updatePatchSettings(completion: @escaping (MedtrumUpdatePatchResult) -> Void) {
        log.info("Update patch settings...")

        ensureConnectedAndActive { error in
            if let error = error {
                self.log.error("Failed to connect to pump: \(error)")
                completion(.failure(error: .connectionFailure))
                return
            }

            let package = SetPatchPacket(
                alarmSettings: self.state.alarmSetting,
                hourlyMaxInsulin: self.state.maxHourlyInsulin,
                dailyMaxInsulin: self.state.maxDailyInsulin,
                expirationTimer: self.state.expiryMode.timer
            )
            let result = self.link.write(package)
            if case let .failure(error) = result {
                self.log.error("Failed to update settings: \(error)")
                completion(.failure(error: .unknownError(reason: error.localizedDescription)))
                return
            }

            self.log.info("Patch settings updated!")
            completion(.success)
        }
    }
}
