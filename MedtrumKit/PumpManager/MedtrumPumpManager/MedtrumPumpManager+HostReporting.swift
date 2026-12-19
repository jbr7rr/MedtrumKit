import LoopKit

public extension MedtrumPumpManager {
    func addStatusObserver(_ observer: PumpManagerStatusObserver, queue: DispatchQueue) {
        statusObservers.insert(observer, queue: queue)
    }

    func removeStatusObserver(_ observer: PumpManagerStatusObserver) {
        statusObservers.removeElement(observer)
    }

    func notifyStateDidChange() {
        refreshLogDeviceIdentifier()
        readTempBasalEndAfterBolus()
        readOpenTempBasalEndsAfterBolus()

        for reporter in bolusProgressReporters.value {
            reporter.update()
        }

        DispatchQueue.main.async {
            let status = self.status(self.state)
            let oldStatus = self.status(self.oldState)

            self.pumpDelegate.notify { delegate in
                delegate?.pumpManagerDidUpdateState(self)
                delegate?.pumpManager(self, didUpdate: status, oldStatus: oldStatus)
            }

            self.statusObservers.forEach { observer in
                observer.pumpManager(self, didUpdate: status, oldStatus: oldStatus)
            }

            self.oldState = MedtrumPumpState(rawValue: self.doseReportLock.withLock { self.state.rawValue })
        }
    }

    internal func emitAlert(alertType: MedtrumAlert, retractingFirst: Bool = false) {
        let alert = alertType.alert
        pumpDelegate.notify { delegate in
            Task {
                if retractingFirst {
                    await delegate?.retractAlert(identifier: alert.identifier)
                }
                await delegate?.issueAlert(alert)
            }

            if let pumpEvent = NewPumpEvent.alert(type: alertType) {
                delegate?.pumpManager(
                    self,
                    hasNewPumpEvents: [pumpEvent],
                    lastReconciliation: self.state.lastSync,
                    replacePendingEvents: false,
                    completion: { error in
                        if let error = error {
                            self.handlePumpDelegateError(method: "hasNewPumpEvents", error)
                        }
                    }
                )
            }
        }
    }

    internal func runningTempBasal() -> [NewPumpEvent] {
        let dose = state.basalDose
        let running = dose.snapshot
        guard dose.type == .tempBasal, !running.isFinished else {
            return []
        }

        return [NewPumpEvent.tempBasal(dose: dose.doseEntry(of: running, isMutable: true))]
    }

    internal func finalizedTempBasal(endedAt: Date) -> [NewPumpEvent] {
        let dose = state.basalDose
        guard dose.type == .tempBasal, dose.finish(.interrupted, endedAt: endedAt, at: now()) else {
            return []
        }

        return openTempBasalEndsFromEstimate(because: "the patch session ended") +
            (estimateFinal(dose, because: "the patch session ended").map { [$0] } ?? [])
    }

    internal func endTempBasalFromEstimate(endedAt: Date, because reason: String) -> [NewPumpEvent] {
        let dose = state.basalDose
        guard dose.type == .tempBasal,
              dose.finish(endedAt >= dose.estimatedEndDate ? .completed : .cancelled, endedAt: endedAt, at: now())
        else {
            return []
        }

        return openTempBasalEndsFromEstimate(because: reason) + (estimateFinal(dose, because: reason).map { [$0] } ?? [])
    }

    func emitReservoirLevel() {
        pumpDelegate.notify { delegate in
            delegate?.pumpManager(
                self,
                didReadReservoirValue: self.state.reservoir.rounded(toPlaces: 1),
                at: Date.now
            ) { result in
                switch result {
                case let .failure(error):
                    self.handlePumpDelegateError(method: "didReadReservoirValue", error)
                case .success:
                    break
                }
            }
        }
    }

    internal func emitBolusEvents(_ events: [NewPumpEvent]) {
        guard let ending = pendingTempBasalEndStorage else {
            emitPumpEvents(events)
            return
        }
        log.info("Reporting the bolus with the temp basal of \(ending.dose.startDate), once its records are read")
        ending.bolusReports += events.filter { $0.dose?.isMutable == false }
    }

    internal func emitPumpEvents(_ events: [NewPumpEvent], replacePendingEvents: Bool = true, unlessTempBasalEndPending: Bool = false) {
        doseReportLock.lock()
        defer { doseReportLock.unlock() }

        if unlessTempBasalEndPending, events.isEmpty, let ending = pendingTempBasalEndStorage {
            log.debug("Not reporting a refresh while the records of the temp basal of \(ending.dose.startDate) are read")
            return
        }

        var events = settleOpenTempBasalEnds() + events
        if let ending = pendingTempBasalEndStorage {
            pendingTempBasalEndStorage = nil
            let reason = "a batch went out before its records were read"
            let finals = openTempBasalEndsFromEstimate(because: reason) + [estimateFinal(ending.dose, because: reason)].compactMap { $0 }
            events = finals + ending.then + ending.bolusReports + events
        }
        var fromLastRun: [NewPumpEvent] = []
        let unread = state.awaitingRecord.filter { dose in
            let snapshot = dose.snapshot
            return dose.type == .tempBasal && !snapshot.isFinalized && !snapshot.endedOpen
        }.sorted { $0.startDate < $1.startDate }
        for dose in unread {
            if let final = estimateFinal(dose, because: "it was saved waiting on its record") {
                fromLastRun.append(final)
            }
        }
        dropExpiredFinals()
        let held = keptBasalDoses
        let inThisBatch = Set(events.map(\.raw))
        let heldBefore = held.compactMap { dose in Self.heldEvent(of: dose).map { (dose: dose, event: $0) } }
            .filter { !inThisBatch.contains($0.event.raw) }
        let resent = heldBefore.filter { held in !heldInFlight.contains { $0 === held.dose } }
        let describe = { (held: [(dose: UnfinalizedDose, event: NewPumpEvent)]) in
            held.map { "\($0.event.title) at \($0.event.date)" }.joined(separator: ", ")
        }
        if !resent.isEmpty {
            log.warning("Reporting again what the host has yet to confirm storing: \(describe(resent))")
        } else if !heldBefore.isEmpty {
            log.debug("Reporting with this batch what the host has yet to confirm storing: \(describe(heldBefore))")
        }
        heldInFlight += held.filter { dose in !heldInFlight.contains { $0 === dose } }
        events = fromLastRun + heldBefore.map(\.event) + events
        let snapshots = state.awaitingRecord.map { (dose: $0, snapshot: $0.snapshot) }
        let finals = snapshots.filter(\.snapshot.isFinalized).map(\.dose)
        let finalEvents = snapshots.compactMap { $0.dose.fixedFinalEvent(of: $0.snapshot) }
        let finalized = Set(finalEvents.map(\.raw)).union(finalizedIdentities.keys)

        events = events.filter { event in
            guard event.dose?.isMutable == true, finalized.contains(event.raw) else {
                return true
            }

            log.warning("Dropping a mutable report of the \(event.title) of \(event.date), it is finalized already")
            return false
        }

        var identities = Set(events.map(\.raw))
        func appendIfMissing(_ event: NewPumpEvent) {
            guard identities.insert(event.raw).inserted else {
                return
            }
            events.append(event)
        }

        finalEvents.forEach(appendIfMissing)

        if replacePendingEvents {
            if let bolusDose = state.bolusDose {
                let bolus = bolusDose.snapshot
                if !bolus.isFinished {
                    appendIfMissing(NewPumpEvent.bolus(dose: bolusDose.doseEntry(of: bolus, isMutable: true)))
                }
            }

            runningTempBasal().forEach(appendIfMissing)

            for (dose, snapshot) in snapshots where !snapshot.isFinalized {
                if let event = NewPumpEvent.finishedDose(dose, entry: dose.doseEntry(of: snapshot, isMutable: true)) {
                    appendIfMissing(event)
                }
            }
        }

        if !finals.isEmpty || !held.isEmpty {
            lastFinalsSentAt = Date.now
        }

        recordStore.store(emitted: events.compactMap(EmittedDose.init))

        pumpDelegate.notify { delegate in
            guard let delegate = delegate else {
                self.log.warning("No pump delegate, not notifying...")
                self.notInFlight(held)
                return
            }

            delegate.pumpManagerDidUpdateState(self)

            for dose in finals {
                self.warnOfBolusCountedAtSessionEnd(dose)
            }

            delegate.pumpManager(
                self,
                hasNewPumpEvents: events,
                lastReconciliation: self.state.lastSync,
                replacePendingEvents: replacePendingEvents
            ) { error in
                if let error = error {
                    self.handlePumpDelegateError(method: "hasNewPumpEvents", error)
                    self.notInFlight(held)
                    return
                }

                self.doseReportLock.withLock {
                    self.loopWatermarkModel.store(events, replacePendingEvents: replacePendingEvents)
                    self.state.loopWatermark = self.loopWatermarkModel.date
                }
                self.acknowledgeHeld(held)
                self.acknowledgeFinals(finals)
            }
        }
    }

    internal func withDoseReportLock<T>(_ body: () -> T) -> T {
        doseReportLock.withLock(body)
    }

    internal func awaitRecord(
        _ dose: UnfinalizedDose,
        _ reason: UnfinalizedDose.FinishReason,
        deliveredUnits: Double? = nil,
        endedAt: Date?
    ) -> [NewPumpEvent] {
        doseReportLock.withLock { () -> [NewPumpEvent] in
            let endedNow = dose.finish(reason, deliveredUnits: deliveredUnits, endedAt: endedAt, at: now())
            let ended = dose.snapshot

            guard !ended.isFinalized else {
                log.warning("The \(dose.type.rawValue) of \(dose.startDate) is finalized already, not awaiting its record")
                return []
            }

            if endedNow {
                log.info(
                    "\(dose.type.rawValue) of \(dose.startDate) \(reason.rawValue), awaiting its record - " +
                        "delivered \(ended.deliveredUnits) U, ended \(endedAt.map { "\($0)" } ?? "unseen"), " +
                        "record \(ended.recordSequence.map { "#\($0)" } ?? "-"), patch start \(ended.pumpStartTime.map { "\($0)" } ?? "-")"
                )
            } else {
                log.info(
                    "\(dose.type.rawValue) of \(dose.startDate) \(reason.rawValue), but it ended already " +
                        "(\(ended.finishReason?.rawValue ?? "-")) - keeping that end, delivered \(ended.deliveredUnits) U"
                )
            }

            state.mutateAwaitingRecord { doses in
                guard !doses.contains(where: { $0 === dose }) else {
                    return
                }
                doses.append(dose)
            }

            return NewPumpEvent.finishedDose(dose, entry: dose.doseEntry(of: ended, isMutable: true)).map { [$0] } ?? []
        }
    }

    /// The latest boluses final from our estimate kept for their record: a patch session's worth, and some
    private static let bolusesFinalWithoutRecordKept = 50

    internal func finalize(
        _ dose: UnfinalizedDose,
        deliveredUnits: Double?,
        endDate: Date? = nil,
        _ outcome: UncertainDelivery.Outcome,
        atSessionEnd: Bool = false
    ) -> NewPumpEvent? {
        if dose.type == .tempBasal, !dose.isFinalized {
            for earlier in openTempBasalEnds where earlier !== dose && earlier.startDate < dose.startDate {
                estimateFinal(earlier, because: "the temp basal of \(dose.startDate) after it goes final")
            }
        }

        guard dose.finalize(deliveredUnits: deliveredUnits, endDate: endDate, at: now()) else {
            log.warning("The \(dose.type.rawValue) of \(dose.startDate) is finalized already, not reporting it again")
            return nil
        }

        settleUncertainDeliveries(of: dose, outcome)

        if dose.type == .bolus {
            let final = dose.snapshot
            if Self.isReleasedDriversBolus(dose, final) {
                state.releasedBolusBacklogRecord = nil
            }
            if !atSessionEnd {
                let taken = settlePossibleBolusRecords(after: dose, outcome)
                if outcome == .byEstimate, let sentAt = final.sentAt {
                    state.bolusesFinalWithoutRecord = Array(
                        (state.bolusesFinalWithoutRecord + [
                            BolusFinalWithoutRecord(
                                units: dose.value,
                                delivered: final.finalDeliveredUnits ?? dose.value,
                                sentAt: sentAt,
                                pumpStartTime: final.pumpStartTime,
                                recordSequence: final.recordSequence,
                                taken: taken,
                                datedByItsAnswer: Self.isReleasedDriversBolus(dose, final)
                            )
                        ]).suffix(Self.bolusesFinalWithoutRecordKept)
                    )
                }
            }
        }

        state.mutateAwaitingRecord { doses in
            guard !doses.contains(where: { $0 === dose }) else {
                return
            }
            doses.append(dose)
        }

        guard let event = dose.finalEvent else {
            return nil
        }

        finalizedIdentities = finalizedIdentities.filter { Date.now.timeIntervalSince($0.value) < Self.finalizedIdentityRetention }
        finalizedIdentities[event.raw] = Date.now
        return event
    }

    internal func emitFinal(_ dose: UnfinalizedDose, deliveredUnits: Double, endDate: Date? = nil) {
        guard let event = finalize(dose, deliveredUnits: deliveredUnits, endDate: endDate, .byRecord) else {
            return
        }
        emitBolusEvents([event])
    }

    private func acknowledgeFinals(_ finals: [UnfinalizedDose]) {
        guard !finals.isEmpty else {
            return
        }

        var acknowledged = 0
        doseReportLock.withLock {
            state.mutateAwaitingRecord { doses in
                let before = doses.count
                doses.removeAll { dose in dose.isFinalized && finals.contains { $0 === dose } }
                acknowledged = before - doses.count
            }
        }

        guard acknowledged > 0 else {
            return
        }

        log.info("The host stored \(acknowledged) final report(s), done with those doses")
        notifyStateDidChange()
    }

    internal static func isUnconfirmedFinalExpired(_ dose: UnfinalizedDose, now: Date = Date.now) -> Bool {
        let final = dose.snapshot
        guard let endDate = final.finalEndDate else {
            return false
        }
        return now.timeIntervalSince(final.finalizedAt ?? endDate) > unconfirmedFinalMaximumAge
    }

    private func dropExpiredFinals() {
        let checkedAt = now()
        var expired: [UnfinalizedDose] = []

        state.mutateAwaitingRecord { doses in
            expired = doses.filter { Self.isUnconfirmedFinalExpired($0, now: checkedAt) }
            doses.removeAll { Self.isUnconfirmedFinalExpired($0, now: checkedAt) }
        }

        for dose in expired {
            log.error("The host never confirmed the final of the \(dose.type.rawValue) of \(dose.startDate), giving up on it")
        }

        let tempBasals = state.awaitingRecord.filter { $0.type == .tempBasal }
        let expiredHeld = state.heldBasalDoses.filter { held in
            checkedAt.timeIntervalSince(held.heldAt) > Self.unconfirmedFinalMaximumAge &&
                !tempBasals.contains { $0.startDate <= held.dose.startDate }
        }.map(\.dose)
        guard !expiredHeld.isEmpty else {
            return
        }
        state.heldBasalDoses.removeAll { held in expiredHeld.contains { $0 === held.dose } }
        heldInFlight.removeAll { dose in expiredHeld.contains { $0 === dose } }
        for dose in expiredHeld {
            log.error("The host never confirmed storing the \(dose.type.rawValue) of \(dose.startDate), giving up on it")
        }
    }

    internal var isUnconfirmedFinalsResendDue: Bool {
        Date.now.timeIntervalSince(lastFinalsSentAt) >= Self.unconfirmedFinalsResendInterval &&
            (state.awaitingRecord.contains(where: \.isFinalized) || !keptBasalDoses.isEmpty)
    }

    private var keptBasalDoses: [UnfinalizedDose] {
        state.heldBasalDoses.map(\.dose).filter { dose in !heldForUnconfirmedRead.contains { $0 === dose } }
    }

    internal func resendUnacknowledgedFinalsIfDue() {
        doseReportLock.withLock {
            if let restored = tempBasalEndFromLastRun,
               now().timeIntervalSince(restored.restoredAt) >= Self.tempBasalEndFromLastRunLinkWait
            {
                giveUpOnTempBasalEndFromLastRun(restored.ending)
            }

            guard isUnconfirmedFinalsResendDue else {
                return
            }

            log.warning(
                "The host has not confirmed \(state.awaitingRecord.filter(\.isFinalized).count) final report(s) and " +
                    "\(keptBasalDoses.count) suspend(s) or resume(s), sending them again"
            )
            emitPumpEvents([], replacePendingEvents: false, unlessTempBasalEndPending: true)
        }
    }

    internal func holdBehindTempBasalEnd(_ next: (dose: UnfinalizedDose, event: NewPumpEvent)) -> Bool {
        guard let pending = pendingTempBasalEndStorage else {
            return false
        }
        hold(next, after: pending)
        return true
    }

    internal func hold(_ next: (dose: UnfinalizedDose, event: NewPumpEvent), after ending: TempBasalEnd) {
        ending.then.append(next.event)
        guard next.dose.type != .tempBasal else {
            return
        }
        state.heldBasalDoses.append(HeldBasalDose(dose: next.dose, heldAt: now()))
    }

    internal func keepUntilStored(_ dose: UnfinalizedDose) {
        guard dose.type == .suspend || dose.type == .resume, !state.heldBasalDoses.contains(where: { $0.dose === dose }) else {
            return
        }
        state.heldBasalDoses.append(HeldBasalDose(dose: dose, heldAt: now()))
    }

    private func acknowledgeHeld(_ held: [UnfinalizedDose]) {
        guard !held.isEmpty else {
            return
        }

        let acknowledged = doseReportLock.withLock { () -> Int in
            heldInFlight.removeAll { dose in held.contains { $0 === dose } }
            let before = state.heldBasalDoses.count
            state.heldBasalDoses.removeAll { heldDose in held.contains { $0 === heldDose.dose } }
            return before - state.heldBasalDoses.count
        }

        if acknowledged > 0 {
            notifyStateDidChange()
        }
    }

    private func notInFlight(_ held: [UnfinalizedDose]) {
        guard !held.isEmpty else {
            return
        }
        doseReportLock.withLock {
            heldInFlight.removeAll { dose in held.contains { $0 === dose } }
        }
    }

    internal static func heldEvent(of dose: UnfinalizedDose) -> NewPumpEvent? {
        switch dose.type {
        case .suspend:
            return NewPumpEvent.suspend(dose: dose.toDoseEntry())
        case .resume:
            return NewPumpEvent.resume(dose: dose.toDoseEntry())
        case .basal:
            return NewPumpEvent.basal(dose: dose.toDoseEntry())
        case .bolus,
             .tempBasal:
            return nil
        }
    }

    internal func noteFinalsFromLastRun() {
        doseReportLock.withLock {
            if state.loopWatermark == nil {
                let finals = state.awaitingRecord.filter { $0.type == .tempBasal }.compactMap(\.finalEndDate)
                let suspends = state.heldBasalDoses.filter { $0.dose.type == .suspend }.map(\.dose.startDate)
                state.loopWatermark = (finals + suspends).max()
            }
            loopWatermarkModel = LoopWatermark(date: state.loopWatermark)
        }
    }
}

private extension EmittedDose {
    init?(_ event: NewPumpEvent) {
        guard let dose = event.dose else {
            return nil
        }

        self.init(
            emittedAt: Date.now,
            kind: dose.type.rawValue.uppercased(),
            start: dose.startDate,
            end: dose.endDate,
            identity: dose.syncIdentifier ?? "-",
            isMutable: dose.isMutable,
            programmed: dose.programmedUnits,
            delivered: dose.deliveredUnits
        )
    }
}
