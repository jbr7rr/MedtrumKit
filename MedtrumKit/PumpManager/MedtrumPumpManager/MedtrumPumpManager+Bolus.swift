import LoopKit

public extension MedtrumPumpManager {
    func createBolusProgressReporter(reportingOn: DispatchQueue) -> (any LoopKit.DoseProgressReporter)? {
        guard let doseEntry = state.bolusDose else {
            return nil
        }

        let reporter = MedtrumDoseProgressReporter(dose: doseEntry, reportingQueue: reportingOn)
        bolusProgressReporters.mutate { reporters in
            reporters.cleanupDeallocatedElements()
            _ = reporters.insert(reporter)
        }

        reporter.update()
        return reporter
    }

    func estimatedDuration(toBolus units: Double) -> TimeInterval {
        units / UnfinalizedDose.observedBolusUnitsPerMinute * TimeInterval(minutes: 1)
    }

    func enactBolus(
        doseId: UUID,
        units: Double,
        activationType: LoopKit.BolusActivationType,
        completion: @escaping (LoopKit.PumpManagerError?) -> Void
    ) {
        let requested = units
        let units = roundToSupportedBolusVolume(units: requested)
        guard units > 0 else {
            log.error("Bolus of \(requested) U is below the patch's minimum of 0.05 U: refused, nothing sent")
            completion(.deviceState(MedtrumConnectError.isBelowMinimumBolus))
            return
        }
        if requested > (supportedBolusVolumes.last ?? 0) + Self.stepNoise {
            log.warning("Bolus of \(requested) U is above the patch's maximum: sending \(units) U")
        } else if units != requested {
            log.info("Bolus of \(requested) U is not on the patch's steps: sending \(units) U")
        }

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

        let duration = estimatedDuration(toBolus: units)
        log.info("Enact bolus - \(units)U, \(duration)sec")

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

            if self.pendingTempBasalEnd != nil {
                self.askForTheRecordOfTheWaitingEnd()
                RecordSyncer.finishTempBasalEnd(
                    pumpManager: self,
                    inCommandUntil: self.now().addingTimeInterval(Self.tempBasalEndReadBudget)
                )
            }

            let sentAt = Date.now
            let sentUptime = self.uptime()
            let sequenceAtSend = max(self.state.currentSequenceNumber, self.state.answeredBolusRecords.max() ?? 0)
            let sequencePatchId = self.state.recordNumbersPatchId

            self.doseReportLock.withLock {
                self.earlyBolusCompletion = nil
                self.state.pendingBolus = PendingBolus(
                    doseId: doseId,
                    units: units,
                    sentAt: sentAt,
                    sequenceAtSend: sequenceAtSend,
                    sequencePatchId: sequencePatchId,
                    automatic: activationType.isAutomatic
                )
                self.pendingDoseHandedOut = false
            }
            guard self.handOverPendingDose(
                "the bolus of \(units) U",
                until: .now() + self.dosingHandOverTimeout,
                orElse: {
                    self.state.pendingBolus = nil
                    if let early = self.earlyBolusCompletion {
                        self.log.error(
                            "A completion of \(early.delivered) U, record \(early.record.map { "#\($0)" } ?? "-"), came " +
                                "while the bolus that is not written waited for the host: dropped"
                        )
                    }
                    self.earlyBolusCompletion = nil
                }
            ) else {
                self.log.warning(
                    "The host did not take the state within \(Int(self.dosingHandOverTimeout)) s, nor read it: the bolus of " +
                        "\(units) U is not written, it fails - not delivered"
                )
                self.notifyStateDidChange()
                completion(.deviceState(MedtrumConnectError.stateNotSaved(tempBasalCancelled: false)))
                return
            }

            let halted = self.doseReportLock.withLock { () -> (halted: Bool, early: EarlyBolusCompletion?) in
                guard self.haltedSince(haltsBefore) else {
                    return (false, nil)
                }
                self.state.pendingBolus = nil
                defer { self.earlyBolusCompletion = nil }
                return (true, self.earlyBolusCompletion)
            }
            if halted.halted {
                self.log.error("The patch showed a halt as the bolus of \(units) U waited for the host: not written, it fails")
                if let early = halted.early {
                    self.log.error(
                        "A completion of \(early.delivered) U, record \(early.record.map { "#\($0)" } ?? "-"), came " +
                            "while the bolus that is not written waited for the host: dropped"
                    )
                }
                self.handOverState(before: "failing the bolus")
                let sessionEnded = self.doseReportLock.withLock { self.state.patchSessionEnded }
                completion(.deviceState(sessionEnded ? MedtrumConnectError.noActivePatch : MedtrumConnectError.isSuspended))
                return
            }

            let writtenAt = Date.now
            let writtenUptime = self.uptime()
            let writeResult = self.link.write(SetBolusPacket(bolusAmount: units))
            let outcome = MedtrumCommandOutcome(writeResult)
            let answeredUptime = self.uptime()

            var writeError: MedtrumWriteError?
            if case let .failure(error) = writeResult {
                writeError = error
            }

            guard outcome == .accepted || outcome == .unknown else {
                self.log.error("Failed to write (\(outcome)): \(writeError?.localizedDescription ?? "-")")
                if let early = self.doseReportLock.withLock({ () -> EarlyBolusCompletion? in
                    self.state.pendingBolus = nil
                    defer { self.earlyBolusCompletion = nil }
                    return self.earlyBolusCompletion
                }) {
                    self.log.error(
                        "A completion of \(early.delivered) U, record \(early.record.map { "#\($0)" } ?? "-"), came " +
                            "while the bolus that failed was sent: dropped"
                    )
                }
                self.handOverState(before: "failing the bolus")
                completion(.communication(writeError))
                return
            }

            let doseEntry = UnfinalizedDose(
                units: units,
                duration: duration,
                activationType: activationType,
                insulinType: self.state.insulinType,
                confirmation: outcome == .unknown ? .uncertain : .confirmed,
                startDate: sentAt
            )
            doseEntry.doseId = doseId
            doseEntry.noteCommand(sentAt: sentAt, uptime: sentUptime, sequence: sequenceAtSend, patchId: sequencePatchId)
            doseEntry.noteWritten(at: writtenAt, uptime: writtenUptime)

            let registered = self.doseReportLock.withLock { () -> (registered: Bool, early: EarlyBolusCompletion?) in
                guard !self.state.patchSessionEnded else {
                    if let final = self.finalizeBolusOfEndedSession(doseEntry, unanswered: outcome != .accepted) {
                        self.emitPumpEvents([final])
                    }
                    return (false, nil)
                }
                if case let .success(data) = writeResult, let response = data as? SetBolusResponse {
                    self.noteBolusAnswer(response, of: doseEntry)
                }
                self.state.bolusDose = doseEntry
                self.state.pendingBolus = nil
                if outcome == .accepted {
                    self.startBolusStallWatch(doseEntry, answeredUptime: answeredUptime)
                }
                self.emitPumpEvents([NewPumpEvent.bolus(unfinalizedDose: doseEntry)], replacePendingEvents: false)
                defer { self.earlyBolusCompletion = nil }
                return (true, self.earlyBolusCompletion)
            }
            self.notifyStateDidChange()

            guard registered.registered else {
                self.warnOfBolusCountedAtSessionEnd(doseEntry)
                completion(outcome == .accepted ? nil : .uncertainDelivery)
                return
            }
            let early = registered.early

            if let early {
                if outcome == .accepted {
                    self.completeBolusEarly(doseEntry, early)
                } else {
                    self.log.warning(
                        "A completion of \(early.delivered) U, record \(early.record.map { "#\($0)" } ?? "-"), came " +
                            "before the bolus went unanswered: counted in full until its record"
                    )
                }
            }

            guard outcome == .accepted else {
                self.log.error(
                    "Bolus of \(units) U went out unanswered (\(writeError?.localizedDescription ?? "-")): it may be " +
                        "delivering. Counted in full until the patch shows it, or its record says otherwise - not sent again"
                )
                self.doseReportLock.withLock {
                    self.noteUncertainDelivery(.bolus, .unanswered, of: doseEntry)
                }
                self.warnOfUncertainBolus(doseEntry)
                completion(.uncertainDelivery)
                return
            }

            completion(nil)
        }
    }

    private func noteBolusAnswer(_ response: SetBolusResponse, of dose: UnfinalizedDose) {
        guard let recordSequence = response.recordSequence, let patchId = response.patchId,
              let startTime = response.startTime
        else {
            log.warning("Set bolus answer carries no record, its record is looked for near when it went out")
            return
        }

        guard patchId == state.patchId.toUInt64() & 0xFFFF else {
            log.error(
                "Set bolus answered for patch \(patchId), this is \(state.patchId.toUInt64()) - " +
                    "its record is looked for near when it went out"
            )
            return
        }

        dose.noteAnswer(recordSequence: recordSequence, pumpStartTime: startTime)
        noteAnsweredBolusRecord(recordSequence)
        log.info("Bolus is record #\(recordSequence), patch start \(startTime)")
    }

    internal func finalizeBolusOfEndedSession(_ dose: UnfinalizedDose, unanswered: Bool) -> NewPumpEvent? {
        state.pendingBolus = nil
        if let early = earlyBolusCompletion {
            log.info(
                "A completion of \(early.delivered) U, record \(early.record.map { "#\($0)" } ?? "-"), came before the " +
                    "answer: the bolus is final at its full amount all the same"
            )
        }
        earlyBolusCompletion = nil

        log.warning(
            "The patch session ended while the bolus of \(dose.value) U was out\(unanswered ? ", unanswered" : ""): sent to " +
                "the old patch, it is final at once at the full amount - nothing of that patch is heard from here on"
        )
        return finalizeInFullAtSessionEnd(dose)
    }

    internal func finalizeInFullAtSessionEnd(_ dose: UnfinalizedDose) -> NewPumpEvent? {
        dose.finish(.interrupted, deliveredUnits: dose.value, endedAt: nil, at: now())
        noteUncertainDelivery(.bolus, .patchDeactivated, of: dose)
        guard let event = finalize(dose, deliveredUnits: dose.value, .byEstimate, atSessionEnd: true) else {
            return nil
        }
        dose.noteSessionEndAlertPending()
        if bolusFromLastRun === dose {
            bolusFromLastRun = nil
        }
        return event
    }

    internal func warnOfBolusCountedAtSessionEnd(_ dose: UnfinalizedDose) {
        guard pumpDelegate.delegate != nil else {
            log.warning("No pump delegate: the bolus of \(dose.value) U counted in full at the session end is told of later")
            return
        }
        guard dose.takeSessionEndAlert() else {
            return
        }
        if dose.confirmation == .uncertain {
            warnOfUncertainBolus(dose)
        } else {
            pumpDelegate.notify { delegate in
                await delegate?.pumpManager(self, didError: .uncertainDelivery)
            }
        }
        emitAlert(alertType: .bolusCountedAsDeliveredAtSessionEnd(units: dose.value, sentAt: dose.sentAt ?? dose.startDate))
        notifyStateDidChange()
    }

    internal func noteAnsweredBolusRecord(_ sequence: Int) {
        doseReportLock.withLock {
            let oldest = state.syncedSequenceNumber - RecordSyncer.Trigger.beforeStop.maxRecords
            state.answeredBolusRecords = Array(
                (state.answeredBolusRecords.filter { $0 > oldest } + [sequence]).suffix(Self.answeredBolusRecordsKept)
            )
        }
    }

    /// Records that cannot be read for long pile them up: past this many, the oldest go
    private static let answeredBolusRecordsKept = 50

    func cancelBolus(completion: @escaping (LoopKit.PumpManagerResult<LoopKit.DoseEntry?>) -> Void) {
        log.info("Cancelling bolus...")

        let cancel = doseReportLock.withLock { state.beginBolusCancel() }
        notifyStateDidChange()

        let finish = { (result: LoopKit.PumpManagerResult<LoopKit.DoseEntry?>) in
            self.doseReportLock.withLock { self.state.endBolusCancel(cancel) }
            self.notifyStateDidChange()
            completion(result)
        }

        ensureConnectedAndActive { error in
            if let error = error {
                self.log.error("Failed to connect: \(error.localizedDescription)")
                finish(.failure(error.pumpManagerError))
                return
            }

            guard self.doseReportLock.withLock({ self.state.isOfTheRunningBolus(cancel) }) else {
                let target = cancel.dose.map { "of \($0.startDate)" } ??
                    cancel.pendingSentAt.map { "sent at \($0)" } ?? "none known"
                self.log.info("The bolus this cancel was asked for (\(target)) is over, or another runs: nothing to cancel, not writing it")
                finish(.success(nil))
                return
            }

            let result = self.link.write(CancelBolusPacket())
            if case let .failure(error) = result {
                self.log.error("Failed to cancel bolus: \(error.localizedDescription)")
                finish(.failure(.communication(error)))
                return
            }

            self.log.info("Bolus cancelled!")

            self.doseReportLock.withLock {
                guard let doseEntry = self.state.bolusDose, !doseEntry.isFinished,
                      cancel.dose.map({ $0 === doseEntry }) ?? true,
                      cancel.pendingSentAt.map({ $0 == doseEntry.sentAt }) ?? true
                else {
                    return
                }

                var events = self.runningTempBasal()
                events.append(contentsOf: self.awaitRecord(doseEntry, .cancelled, endedAt: Date.now))
                self.endBolusStallWatch(
                    doseEntry,
                    delivered: doseEntry.deliveredUnits,
                    receivedAt: self.now(),
                    receivedUptime: self.uptime(),
                    "cancelled"
                )
                self.state.bolusDose = nil
                self.state.lastSync = Date.now
                self.emitBolusEvents(events)
            }

            finish(.success(nil))
        }
    }
}
