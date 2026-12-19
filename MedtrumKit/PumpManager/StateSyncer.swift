import LoopKit

enum StateSyncer {
    private static let logger = MedtrumLogger(category: "StateSyncer")

    static func sync(
        syncResponse: SynchronizePacketResponse,
        state: MedtrumPumpState,
        pumpManager: MedtrumPumpManager,
        duringReconnect: Bool,
        fullSync: Bool
    ) {
        let syncDate = Date.now

        let taken = pumpManager.withDoseReportLock { () -> (response: SynchronizePacketResponse, startsSession: Bool)? in
            switch baseResetCheck(syncResponse: syncResponse, state: state) {
            case .reset:
                guard !pumpManager.isDeactivatingPatch else {
                    break
                }

                pumpManager.handleBaseReset(
                    deliveryStoppedAt: deliveryStoppedAt(syncResponse: syncResponse, state: state, receivedAt: syncDate)
                )
                return nil

            case .unconfirmed:
                logger.warning("Activated patch reported state none without a new patch id, ignoring")
                return nil

            case .noReset:
                break
            }

            if isEndedSessionsPatchRunning(syncResponse: syncResponse, state: state) {
                logger.info("Status of the previous patch, running, its session ended: not taken - \(syncResponse.state.description)")
                if fullSync {
                    pumpManager.noteStatusOfThePreviousPatch(at: syncDate)
                }
                return nil
            }

            let expectedPatchId = state.patchSessionEnded ? 0 : state.patchId.toUInt64()
            let syncResponse = syncResponse.validated(expectedPatchId: expectedPatchId)

            StateSyncer.updatePumpState(syncResponse: syncResponse, pumpManager: pumpManager, receivedAt: syncDate)
            if state.activationSentAt != nil, [PatchState.idle, .filled, .priming].contains(syncResponse.state) {
                logger.info("A patch is being set up, \(syncResponse.state.description): the activation sent before is done with")
                state.activationSentAt = nil
            }
            return (syncResponse, showsActivatedPatch(syncResponse: syncResponse, state: state))
        }
        guard let taken else {
            return
        }
        let syncResponse = taken.response
        defer {
            if taken.startsSession {
                pumpManager.startSessionOfActivatedPatchSoon()
            }
        }

        let hasActivatedPatch = syncResponse.state.rawValue >= PatchState.active.rawValue

        if let reservoir = syncResponse.reservoir {
            if hasActivatedPatch,
               let lowReservoirWarning = state.lowReservoirWarning,
               state.reservoir > lowReservoirWarning,
               reservoir < lowReservoirWarning
            {
                pumpManager.emitAlert(alertType: .lowReservoir(level: reservoir))
            }

            if state.reservoir != reservoir {
                state.reservoir = reservoir

                if fullSync, hasActivatedPatch {
                    pumpManager.emitReservoirLevel()
                }
            }

            if hasActivatedPatch, state.initialReservoir == nil {
                state.initialReservoir = reservoir
            }
        }

        if let prime = syncResponse.primeProgress {
            state.primeProgress = prime
        }

        if let battery = syncResponse.battery {
            state.battery = battery.voltageB
        }

        if let startTime = syncResponse.startTime {
            state.patchActivatedAt = startTime
        }

        if let storage = syncResponse.storage, !state.patchSessionEnded ||
            (syncResponse.state.isRunning && UInt64(storage.patchId) != state.previousPatch?.patchId.toUInt64())
        {
            let patchId = UInt64(storage.patchId).toData(length: 4)
            if state.patchId != patchId {
                logger.info("New patch id \(patchId.hexEncodedString()), resetting the record sequence")
                let replaced = state.patchId
                state.patchId = patchId
                state.resetRecordSequence()
                state.sessionStartSequence = Int(storage.sequence)
                pumpManager.recordStore.clear()
                pumpManager.pruneRecordHistory(replacing: replaced)
                state.lastSegmentStart = nil
            } else if state.sessionStartSequence == nil {
                logger.info("No session start known for patch \(patchId.hexEncodedString()), taking it up at record \(storage.sequence)")
                state.sessionStartSequence = Int(storage.sequence)
            }

            state.currentSequenceNumber = max(state.currentSequenceNumber, Int(storage.sequence))
            if Int(storage.sequence) >= state.currentSequenceNumber {
                pumpManager.noteRecordSequenceConfirmed(
                    receivedAt: syncResponse.receivedAt, receivedUptime: syncResponse.receivedUptime
                )
            }
        }

        if let basal = syncResponse.basal, state.sessionStartSequence != nil {
            state.currentSequenceNumber = max(state.currentSequenceNumber, Int(basal.sequence))
        }

        let receivedAt = syncResponse.receivedAt
        let receivedUptime = syncResponse.receivedUptime

        pumpManager.noteStatusHandled(
            halted: syncResponse.state.isDeliveryHalted || syncResponse.basal.map { $0.type.isSuspendedByPump() } == true
        )

        var namedTempBasalEnd = false
        if let storage = syncResponse.storage,
           pumpManager.namesRecordOfTempBasalEnd(
               Int(storage.sequence),
               patchId: UInt64(storage.patchId),
               receivedUptime: receivedUptime
           )
        {
            let tempBasalRunning = pumpManager.withDoseReportLock {
                pumpManager.state.basalDose.type == .tempBasal && !pumpManager.state.basalDose.isFinished
            }
            let readNow = fullSync && !duringReconnect && tempBasalRunning && pumpManager.finishPendingTempBasalEndIfFree()
            namedTempBasalEnd = !readNow
        }

        var events: [NewPumpEvent] = []
        var endedTempBasal = false
        if syncResponse.state.isDeliveryHalted {
            if let suspended = recordSuspendIfDelivering(
                pumpManager: pumpManager,
                basal: syncResponse.basal,
                basalIsCurrent: false,
                suspendTime: syncResponse.suspendTime,
                storage: syncResponse.storage,
                receivedAt: receivedAt,
                receivedUptime: receivedUptime
            ) {
                events.append(contentsOf: suspended.events)
                endedTempBasal = suspended.endedTempBasal
                state.basalState = .suspended
            }
        } else if let basal = syncResponse.basal {
            pumpManager.withDoseReportLock {
                pumpManager.noteSegmentStart(basal.startTime)
            }

            switch basal.type {
            case .ABSOLUTE_TEMP,
                 .RELATIVE_TEMP:
                pumpManager.followTempBasalSegment(
                    basal,
                    fullSync: fullSync,
                    receivedAt: receivedAt,
                    receivedUptime: receivedUptime
                )

            case .STOP,
                 .STOP_BASE_FAULT,
                 .STOP_BATTERY_EMPTY,
                 .STOP_DISCARD,
                 .STOP_EMPTY,
                 .STOP_EXPIRED,
                 .STOP_OCCLUSION,
                 .STOP_PATCH_FAULT,
                 .STOP_PATCH_FAULT2,
                 .SUSPEND_AUTO,
                 .SUSPEND_KEY_LOST,
                 .SUSPEND_LOW_GLUCOSE,
                 .SUSPEND_MANUAL,
                 .SUSPEND_MORE_THAN_MAX_PER_DAY,
                 .SUSPEND_MORE_THAN_MAX_PER_HOUR,
                 .SUSPEND_PREDICT_LOW_GLUCOSE:
                if let suspended = recordSuspendIfDelivering(
                    pumpManager: pumpManager,
                    basal: basal,
                    basalIsCurrent: true,
                    suspendTime: syncResponse.suspendTime,
                    storage: syncResponse.storage,
                    receivedAt: receivedAt,
                    receivedUptime: receivedUptime
                ) {
                    events.append(contentsOf: suspended.events)
                    endedTempBasal = suspended.endedTempBasal
                    state.basalState = .suspended
                }

            default:
                if let resumed = scheduleShown(basal, receivedAt: receivedAt, receivedUptime: receivedUptime, pumpManager: pumpManager) {
                    events.append(contentsOf: resumed.events)
                    endedTempBasal = resumed.endedTempBasal
                }
            }
        }

        if namedTempBasalEnd {
            endedTempBasal = true
        }

        if pumpManager.readsTempBasalEndFromLastRun() {
            endedTempBasal = true
        }

        let isUsable = !syncResponse.invalidPayload && !syncResponse.truncated

        pumpManager.checkBolusStall(syncResponse, usable: isUsable, duringReconnect: duringReconnect, fullSync: fullSync)

        if let bolus = syncResponse.bolus {
            if !bolus.completed {
                pumpManager.updateBolusProgress(
                    delivered: bolus.delivered,
                    fullSync: fullSync,
                    receivedAt: receivedAt,
                    receivedUptime: receivedUptime
                )
            } else if !fullSync,
                      !pumpManager.completeBolus(delivered: bolus.delivered, receivedAt: receivedAt, receivedUptime: receivedUptime)
            {
                pumpManager.noteCompletionWithNoBolusRunning(
                    delivered: bolus.delivered,
                    record: syncResponse.storage.map { Int($0.sequence) },
                    receivedAt: receivedAt,
                    receivedUptime: receivedUptime
                )
            }
        }

        if fullSync, isUsable, syncResponse.bolus?.completed != false {
            if let bolus = syncResponse.bolus, let storage = syncResponse.storage {
                pumpManager.completeBolusByItsRecord(
                    delivered: bolus.delivered,
                    newestRecord: Int(storage.sequence),
                    receivedAt: receivedAt,
                    receivedUptime: receivedUptime
                )
            }
            pumpManager.checkBolusDone(receivedAt: receivedAt, receivedUptime: receivedUptime)
        }

        var endReadDeferred = false
        if endedTempBasal {
            if !fullSync || duringReconnect || pumpManager.isCommandActive || !pumpManager.finishPendingTempBasalEndIfFree() {
                pumpManager.finishPendingTempBasalEndSoon()
                endReadDeferred = true
            }
        }

        if (fullSync && isUsable) || !events.isEmpty {
            if isUsable {
                pumpManager.state.lastSync = syncDate
            }
            if !endReadDeferred || !events.isEmpty {
                if !events.isEmpty {
                    pumpManager.releaseHeldForUnconfirmedRead()
                }
                pumpManager.emitPumpEvents(events, unlessTempBasalEndPending: true)
            }
        }

        pumpManager.notifyStateDidChange()
    }

    private static func scheduleShown(
        _ basal: BasalData,
        receivedAt: Date,
        receivedUptime: TimeInterval,
        pumpManager: MedtrumPumpManager
    ) -> (events: [NewPumpEvent], endedTempBasal: Bool)? {
        pumpManager.withDoseReportLock { () -> (events: [NewPumpEvent], endedTempBasal: Bool)? in
            let endsUnconfirmed = pumpManager.noteSegmentAfterUnconfirmedTempBasal(
                startingAt: basal.startTime,
                receivedAt: receivedAt,
                receivedUptime: receivedUptime
            )

            guard let resumed = resumeSchedule(
                pumpManager: pumpManager,
                basal: basal,
                receivedAt: receivedAt,
                receivedUptime: receivedUptime
            ) else {
                return nil
            }
            if endsUnconfirmed {
                pumpManager.state.basalState = .active
            }
            return resumed
        }
    }

    static func replayScheduleSetAside(
        _ basal: BasalData,
        receivedAt: Date,
        receivedUptime: TimeInterval,
        pumpManager: MedtrumPumpManager
    ) {
        logger.info("Taking the scheduled basal since \(basal.startTime) a status showed while the cancel was in flight")
        guard let resumed = scheduleShown(basal, receivedAt: receivedAt, receivedUptime: receivedUptime, pumpManager: pumpManager) else {
            return
        }
        if resumed.endedTempBasal {
            pumpManager.finishPendingTempBasalEndSoon()
        } else if !resumed.events.isEmpty {
            pumpManager.emitPumpEvents(resumed.events)
        }
        pumpManager.notifyStateDidChange()
    }

    private static func recordSuspendIfDelivering(
        pumpManager: MedtrumPumpManager,
        basal: BasalData?,
        basalIsCurrent: Bool,
        suspendTime: Date?,
        storage: StorageData?,
        receivedAt: Date,
        receivedUptime: TimeInterval
    ) -> (events: [NewPumpEvent], endedTempBasal: Bool)? {
        let patchTime = suspendTime ?? basal.flatMap { $0.type.isSuspendedByPump() ? $0.startTime : nil }

        return pumpManager.withDoseReportLock { () -> (events: [NewPumpEvent], endedTempBasal: Bool)? in
            if let patchTime {
                pumpManager.noteSegmentAfterUnconfirmedTempBasal(
                    startingAt: patchTime,
                    receivedAt: receivedAt,
                    receivedUptime: receivedUptime
                )
            }

            let state = pumpManager.state
            let dose = state.basalDose
            guard dose.type == .basal || dose.type == .resume || dose.type == .tempBasal else {
                return ([], false)
            }

            if dose.type == .tempBasal, MedtrumPumpManager.statusPredatesCommand(
                of: dose.snapshot, receivedAt: receivedAt, receivedUptime: receivedUptime
            ) {
                logger.warning("Status received at \(receivedAt) shows a suspend, from before the temp basal of \(dose.startDate)")
                return nil
            }

            let eventTime = patchTime.map {
                pumpManager.suspendOnOurClock(of: dose, patchTime: $0, notAfter: receivedAt)
            } ?? max(receivedAt, MedtrumPumpManager.earliestAfter(dose))

            let suspendDose = UnfinalizedDose(suspendStartTime: eventTime)
            let suspended = NewPumpEvent.suspend(dose: suspendDose.toDoseEntry())
            let lastRecord = storage.map { Int($0.sequence) } ?? (basalIsCurrent ? basal.map { Int($0.sequence) } : nil)
            let ending = pumpManager.beginTempBasalEnd(
                endedAt: eventTime,
                patchEnd: patchTime,
                lastRecord: lastRecord,
                awaitsRecordAfter: lastRecord == nil ? receivedUptime : nil,
                then: (suspendDose, suspended)
            )
            state.basalDose = suspendDose

            if ending {
                return ([], true)
            }
            if pumpManager.holdForUnconfirmedRead(suspendDose) {
                return ([], false)
            }
            if pumpManager.holdBehindTempBasalEnd((suspendDose, suspended)) {
                return ([], true)
            }
            pumpManager.keepUntilStored(suspendDose)
            return ([suspended], false)
        }
    }

    private static func resumeSchedule(
        pumpManager: MedtrumPumpManager,
        basal: BasalData,
        receivedAt: Date,
        receivedUptime: TimeInterval
    ) -> (events: [NewPumpEvent], endedTempBasal: Bool)? {
        pumpManager.withDoseReportLock { () -> (events: [NewPumpEvent], endedTempBasal: Bool)? in
            let state = pumpManager.state
            let dose = state.basalDose

            guard !state.patchSessionEnded else {
                logger.info("Status shows the scheduled basal since \(basal.startTime), no session runs: nothing resumed")
                return nil
            }

            switch dose.type {
            case .tempBasal:
                let running = dose.snapshot
                if MedtrumPumpManager.statusPredatesCommand(of: running, receivedAt: receivedAt, receivedUptime: receivedUptime) {
                    logger.warning(
                        "Status received at \(receivedAt) shows the scheduled basal, from before the command of the temp " +
                            "basal of \(dose.startDate) went out: not ending it"
                    )
                    return nil
                }

                if pumpManager.isCancelInFlight(of: dose) {
                    logger.info(
                        "Status shows the scheduled basal since \(basal.startTime), the cancel of the temp basal of " +
                            "\(dose.startDate) in flight: the command reports what follows it, set aside should the cancel fail"
                    )
                    pumpManager.setAsideForTheCancel(basal, receivedAt: receivedAt, receivedUptime: receivedUptime)
                    return nil
                }

                if let pumpStartTime = running.pumpStartTime, basal.startTime <= pumpStartTime {
                    logger.warning(
                        "Status shows the scheduled basal since \(basal.startTime), no later than the temp basal of " +
                            "\(dose.startDate) started (\(pumpStartTime)): not ending it"
                    )
                    return nil
                }

                let endedAt = pumpManager.endOnOurClock(of: dose, patchTime: basal.startTime, notAfter: receivedAt)
                let basalDose = UnfinalizedDose(
                    basalRate: state.currentBaseBasalRate,
                    insulinType: state.insulinType,
                    startDate: endedAt
                )
                if let paired = pumpManager.patchTimePaired(with: endedAt, endOf: dose, at: basal.startTime) {
                    basalDose.setPumpStartTime(paired)
                }
                let scheduled = NewPumpEvent.basal(dose: basalDose.toDoseEntry())
                let ending = pumpManager.beginTempBasalEnd(
                    endedAt: endedAt,
                    patchEnd: basal.startTime,
                    lastRecord: Int(basal.sequence),
                    then: (basalDose, scheduled)
                )
                state.basalDose = basalDose

                return ending ? ([], true) : ([scheduled], false)

            case .suspend:
                let resumeDose = UnfinalizedDose(
                    resumeStartTime: pumpManager.patchTimeOnOurClock(
                        basal.startTime,
                        notBefore: MedtrumPumpManager.earliestResume(after: dose.startDate),
                        notAfter: receivedAt
                    ),
                    insulinType: state.insulinType
                )
                state.basalDose = resumeDose

                if pumpManager.holdWithHeldSuspend(resumeDose) {
                    return ([], false)
                }
                let resumed = NewPumpEvent.resume(dose: resumeDose.toDoseEntry())
                if pumpManager.holdBehindTempBasalEnd((resumeDose, resumed)) {
                    return ([], true)
                }
                pumpManager.keepUntilStored(resumeDose)
                return ([resumed], false)

            default:
                return ([], false)
            }
        }
    }

    static func isEndedSessionsPatchRunning(syncResponse: SynchronizePacketResponse, state: MedtrumPumpState) -> Bool {
        guard state.patchSessionEnded, syncResponse.state.isRunning else {
            return false
        }
        let ids = [syncResponse.storage?.patchId, syncResponse.basal?.patchId].compactMap { $0 }.map { UInt64($0) & 0xFFFF }
        let previous = state.previousPatch.flatMap { $0.patchId.isEmpty ? nil : $0.patchId.toUInt64() & 0xFFFF }
        if let previous, ids.contains(previous) {
            return true
        }

        guard state.basalDose.type == .suspend, ids.isEmpty || previous == nil else {
            return false
        }
        return !isNextPatchSeen(state.pumpState)
    }

    static func showsActivatedPatch(syncResponse: SynchronizePacketResponse, state: MedtrumPumpState) -> Bool {
        guard state.patchSessionEnded, state.activationSentAt != nil, syncResponse.state.isRunning,
              !syncResponse.invalidPayload, !syncResponse.truncated
        else {
            return false
        }
        let ids = [syncResponse.storage?.patchId, syncResponse.basal?.patchId].compactMap { $0 }.map { UInt64($0) & 0xFFFF }
        let previous = state.previousPatch.flatMap { $0.patchId.isEmpty ? nil : $0.patchId.toUInt64() & 0xFFFF }
        return !ids.isEmpty && (previous.map { !ids.contains($0) } ?? true)
    }

    private static func isNextPatchSeen(_ pumpState: PatchState) -> Bool {
        pumpState.isRunning || (pumpState.isSetup && pumpState != .none && pumpState != .idle)
    }

    enum BaseResetCheck {
        case noReset
        case reset
        case unconfirmed
    }

    static func baseResetCheck(syncResponse: SynchronizePacketResponse, state: MedtrumPumpState) -> BaseResetCheck {
        guard !state.pumpState.isSetup, syncResponse.state.isSetup,
              !state.stoppedWithNoSession, !(state.patchSessionEnded && state.basalDose.type == .suspend)
        else {
            return .noReset
        }

        guard syncResponse.state == .none else {
            return .reset
        }

        guard let storage = syncResponse.storage, !state.patchId.isEmpty else {
            return .unconfirmed
        }

        return UInt64(storage.patchId) != state.patchId.toUInt64() ? .reset : .unconfirmed
    }

    static func deliveryStoppedAt(
        syncResponse: SynchronizePacketResponse,
        state: MedtrumPumpState,
        receivedAt: Date
    ) -> Date {
        guard let patchAge = syncResponse.patchAge else {
            return receivedAt
        }

        let bootedAt = receivedAt.addingTimeInterval(-TimeInterval(patchAge))
        return min(max(bootedAt, state.lastSync), receivedAt)
    }

    public static func fetchPatchTimeIfStale(pumpManager: MedtrumPumpManager) {
        let age = Date.now.timeIntervalSince(pumpManager.state.pumpTimeSyncedAt)
        guard age > MedtrumPumpManager.patchTimeRefreshInterval else {
            return
        }

        _ = pumpManager.betweenCommands {
            fetchPatchTime(pumpManager: pumpManager)
        }
    }

    public static func fetchPatchTime(pumpManager: MedtrumPumpManager) {
        let timeData = pumpManager.link.write(GetTimePacket())

        switch timeData {
        case let .failure(error: error):
            logger.warning("Failed to get current Patch time: \(error.errorDescription)")
            return
        case let .success(data: data):
            guard let timeResponse = data as? GetTimePacketResponse else {
                logger.error("Failed to get time: invalid response")
                return
            }

            pumpManager.state.pumpTime = timeResponse.time
            pumpManager.state.pumpTimeSyncedAt = Date.now
            pumpManager.notifyStateDidChange()
        }
    }

    public static func syncTime(pumpManager: MedtrumPumpManager) {
        let timeData = pumpManager.link.write(SetTimePacket(date: Date.now))
        switch timeData {
        case let .failure(error: error):
            logger.error("Failed to sync time: \(error.errorDescription)")
            return
        default:
            break
        }

        let timeZonePacket = SetTimeZonePacket(date: Date.now, timeZone: TimeZone.current)
        let timeZoneData = pumpManager.link.write(timeZonePacket)
        switch timeZoneData {
        case let .failure(error: error):
            logger.error("Failed to sync timezone: \(error.errorDescription)")
            return
        default:
            pumpManager.state.patchUTCOffset = timeZonePacket.utcOffset
            StateSyncer.fetchPatchTime(pumpManager: pumpManager)
        }
    }

    private static func updatePumpState(syncResponse: SynchronizePacketResponse, pumpManager: MedtrumPumpManager, receivedAt: Date) {
        let previousState = pumpManager.state.pumpState
        pumpManager.state.pumpState = syncResponse.state
        if !syncResponse.state.isDelivering {
            pumpManager.state.lastShownNotDeliveringAt = receivedAt
        }

        guard syncResponse.state != previousState else {
            return
        }

        switch syncResponse.state {
        case .dailyMaxSuspended:
            pumpManager.emitAlert(alertType: .patchDailyMaxNotification)
        case .hourlyMaxSuspended:
            pumpManager.emitAlert(alertType: .patchHourlyMaxNotification)
        case .occlusion:
            pumpManager.retractBolusStallAlerts(because: "the patch raised an occlusion")
            pumpManager.emitAlert(alertType: .occlusionNotification)
        case .baseFault,
             .patchFault,
             .patchFaultd2:
            pumpManager.retractBolusStallAlerts(because: "the patch raised a fault")
            pumpManager.emitAlert(alertType: .patchFaultNotification)
        case .reservoirEmpty:
            pumpManager.retractBolusStallAlerts(because: "the patch raised its reservoir empty")
            pumpManager.emitAlert(alertType: .reservoirEmptyNotification)
        default:
            break
        }
    }
}
