import LoopKit

struct BolusStallWatch {
    let dose: UnfinalizedDose
    var judgedFrom: TimeInterval
    var lastHeardAt: TimeInterval
    var statusesSinceStep = 0
    var longestGap: TimeInterval = 0
    var stalled: Bool
    var stepsAtPaceSinceStall = 0
    var silenced = false
}

extension MedtrumPumpManager {
    /// No step for longer than this while the patch keeps answering: stalled. 7,550 step intervals of 1,456 boluses in
    /// the user's logs (June-November 2026): p99 8.8 s, the longest 17.0 s - a step displaced by a full status or a
    /// notification in between; the longest silence before the first step, between steps or before the completion of
    /// a bolus judged, 17.0 s. The stall of 2026-10-13: 40, 38, 36, 34, ... s.
    static let bolusStallThreshold: TimeInterval = 25

    /// A gap closed above this is logged, for tuning the threshold; a step closing one at most this long is at the patch's
    /// pace
    static let bolusSlowStepGap: TimeInterval = MedtrumPumpManager.bolusStallThreshold / 2

    /// A smaller bolus is not judged: it is done before it could stall visibly. The slowest patch's own pace is 8.2 s a
    /// step of 0.1 U (the slowest bolus's median interval, 0.73 U/min): 0.3 U is done in 24.6 s, under the threshold.
    /// Leaves most SMBs out (1,657 of 2,765 boluses in the logs), whose completion can come well after their last step.
    static let bolusStallMinimumUnits = 0.35

    /// Steps at the patch's pace in a row - the completion the last - after which a stalled bolus that completed in full
    /// was delivered slowly: its warning is retracted
    static let bolusStallResumeSteps = 3

    /// No usable status for longer than this: the link was gone, not the bolus - judged from the next status on. While a
    /// bolus ran on a working link the patch was never silent longer than 14.3 s; the stall's steps came 40 s apart at
    /// most, with nothing in between where the patch sends only its steps - as it does in 2 of 3 boluses.
    static let bolusLinkSilence: TimeInterval = 60

    internal func startBolusStallWatch(_ dose: UnfinalizedDose, answeredUptime: TimeInterval) {
        bolusStallWatch = BolusStallWatch(
            dose: dose,
            judgedFrom: answeredUptime,
            lastHeardAt: answeredUptime,
            stalled: false,
            silenced: isBolusStallSilenced(dose)
        )
        if !isBolusStallSilenced(dose) {
            bolusStallSilencedSentAt = nil
        }
    }

    internal func checkBolusStall(_ status: SynchronizePacketResponse, usable: Bool, duringReconnect: Bool, fullSync: Bool) {
        let receivedUptime = status.receivedUptime

        doseReportLock.withLock {
            guard let dose = state.bolusDose else {
                bolusStallWatch = nil
                return
            }
            let running = dose.snapshot
            guard usable, !running.isFinished, running.confirmation == .confirmed,
                  !Self.statusPredatesCommand(of: running, receivedAt: status.receivedAt, receivedUptime: receivedUptime)
            else {
                return
            }

            guard var watch = bolusStallWatch, watch.dose === dose else {
                bolusStallWatch = BolusStallWatch(
                    dose: dose,
                    judgedFrom: receivedUptime,
                    lastHeardAt: receivedUptime,
                    stalled: isNotedStalled(dose),
                    silenced: isBolusStallSilenced(dose)
                )
                return
            }
            defer { bolusStallWatch = watch }
            guard !watch.silenced else {
                return
            }

            let silence = receivedUptime - watch.lastHeardAt
            watch.lastHeardAt = max(watch.lastHeardAt, receivedUptime)
            guard !duringReconnect, state.isConnected, silence <= Self.bolusLinkSilence, !status.state.isDeliveryHalted else {
                if silence > Self.bolusLinkSilence {
                    log.info("Bolus progress: nothing heard for \(Int(silence)) s - the link's, not judged")
                }
                watch.judgedFrom = receivedUptime
                watch.statusesSinceStep = 0
                return
            }

            let lastStep = running.lastProgressUnits ?? running.deliveredUnits
            let gap = receivedUptime - max(running.lastProgressUptime ?? watch.judgedFrom, watch.judgedFrom)
            let closes = status.bolus.map { bolus in
                bolus.completed ? !fullSync : RecordSyncer.steps(bolus.delivered) > RecordSyncer.steps(lastStep)
            } ?? false
            let judged = RecordSyncer.steps(dose.value) >= RecordSyncer.steps(Self.bolusStallMinimumUnits) &&
                RecordSyncer.steps(lastStep) < RecordSyncer.steps(dose.value)

            if judged, gap > Self.bolusStallThreshold {
                noteBolusStalled(dose, for: gap)
                if !watch.stalled {
                    watch.stalled = true
                    log.warning(
                        "Bolus stalled: no progress past \(lastStep) U of \(dose.value) U for \(Int(gap)) s, the patch " +
                            "answering (\(watch.statusesSinceStep) statuses since the last step\(closes ? ", this one a step" : "")) " +
                            "- possible occlusion. Warned of; counted as before"
                    )
                    emitStallWarning(.bolusStalled(delivered: lastStep, units: dose.value, stalledFor: gap), of: dose)
                }
            }

            guard closes else {
                watch.statusesSinceStep += 1
                return
            }
            if gap > Self.bolusSlowStepGap {
                log.info(
                    "Bolus progress gap: \(Int(gap)) s to \(status.bolus?.completed == true ? "its completion" : "a step") " +
                        "past \(lastStep) U of \(dose.value) U, \(watch.statusesSinceStep) statuses in between"
                )
            }
            watch.longestGap = max(watch.longestGap, gap)
            if watch.stalled {
                watch.stepsAtPaceSinceStall = gap <= Self.bolusSlowStepGap ? watch.stepsAtPaceSinceStall + 1 : 0
            }
            watch.statusesSinceStep = 0
        }
    }

    internal func endBolusStallWatch(
        _ dose: UnfinalizedDose,
        delivered: Double,
        receivedAt: Date,
        receivedUptime: TimeInterval,
        _ ending: String,
        endSeen: Bool = true
    ) {
        let watch = bolusStallWatch?.dose === dose ? bolusStallWatch : nil
        if watch != nil {
            bolusStallWatch = nil
        }

        let running = dose.snapshot
        let elapsed = running.writtenUptime.map { receivedUptime - $0 } ??
            receivedAt.timeIntervalSince(running.writtenAt ?? dose.startDate)
        let pace = elapsed > 0 ? (delivered / (elapsed / 60)).rounded(toPlaces: 2) : 0
        let stalled = watch?.stalled ?? isNotedStalled(dose)
        log.info(
            "Bolus pace: \(delivered.rounded(toPlaces: 2)) U of \(dose.value) U in \(Int(elapsed)) s (\(pace) U/min), " +
                "longest gap \(watch.map { "\(Int($0.longestGap)) s" } ?? "not judged")\(stalled ? ", stalled" : "") - \(ending)"
        )

        guard stalled else {
            return
        }
        guard endSeen else {
            log.warning("The stalled bolus of \(dose.startDate) ended unseen - \(ending): its warning stands")
            return
        }
        guard RecordSyncer.steps(delivered) >= RecordSyncer.steps(dose.value) else {
            log.info(
                "The stalled bolus of \(dose.startDate) ended short, at \(delivered) U: its warning retracted, the end tells"
            )
            retractBolusStallAlert()
            return
        }
        guard let watch, watch.stepsAtPaceSinceStall >= Self.bolusStallResumeSteps else {
            log.warning(
                "The stalled bolus of \(dose.startDate) completed in full, not at the patch's pace: still warned of - the " +
                    "patch counts it whether it went in or not"
            )
            return
        }
        log.info(
            "The stalled bolus of \(dose.startDate) went on at the patch's pace and completed in full: delivered slowly, " +
                "its warning retracted"
        )
        noteBolusStallResumed(dose)
        retractBolusStallAlert()
    }

    internal func retractBolusStallAlerts(because reason: String) {
        let stalled = doseReportLock.withLock { () -> Int in
            bolusStallWatch?.silenced = true
            if let sentAt = state.bolusDose.map({ UncertainDelivery.DoseKey($0).sentAt }) ?? state.pendingBolus?.sentAt {
                bolusStallSilencedSentAt = sentAt
            }
            return stallWarningsNoted
        }
        guard stalled > 0 else {
            return
        }
        log.info("The stall warning retracted, \(stalled) bolus(es) noted stalled: \(reason)")
        retractBolusStallAlert()
    }

    private func retractBolusStallAlert() {
        pumpDelegate.notify { delegate in
            Task {
                await delegate?.retractAlert(identifier: MedtrumAlert.bolusStalledIdentifier)
            }
        }
    }

    private func emitStallWarning(_ warning: MedtrumAlert, of dose: UnfinalizedDose) {
        let key = UncertainDelivery.DoseKey(dose)
        let replacing = state.uncertainDeliveries.contains {
            $0.kind == .bolus && $0.stalledFor != nil && !$0.stallResumed && !$0.isOf(key)
        }
        if replacing {
            log.info("The stall warning of a bolus before it retracted, to be issued again")
        }
        emitAlert(alertType: warning, retractingFirst: replacing)
    }

    private var stallWarningsNoted: Int {
        state.uncertainDeliveries.filter { $0.kind == .bolus && $0.stalledFor != nil && !$0.stallResumed }.count
    }

    private func isBolusStallSilenced(_ dose: UnfinalizedDose) -> Bool {
        bolusStallSilencedSentAt == UncertainDelivery.DoseKey(dose).sentAt
    }

    private func isNotedStalled(_ dose: UnfinalizedDose) -> Bool {
        let key = UncertainDelivery.DoseKey(dose)
        return state.uncertainDeliveries.contains { $0.kind == .bolus && $0.isOf(key) && $0.stalledFor != nil }
    }
}
