import LoopKit

public extension MedtrumPumpManager {
    func suspendDelivery(completion: @escaping ((any Error)?) -> Void) {
        suspendPatch(duration: .minutes(120), completion: completion)
    }

    func suspendPatch(duration: TimeInterval, completion: @escaping ((any Error)?) -> Void) {
        log.info("Suspending delivery...")

        ensureConnectedAndActive { error in
            if let error = error {
                self.log.error("Failed to connect: \(error.localizedDescription)")
                completion(error)
                return
            }

            let sequenceBefore = self.state.currentSequenceNumber
            let result = self.link.write(SuspendPumpPacket(duration: duration))
            if case let .failure(error) = result {
                self.log.error("Failed to suspend delivery: \(error.localizedDescription)")
                completion(error)
                return
            }
            let start = self.now()

            let endRecord = self.awaitSuspendAnnouncement(after: sequenceBefore)
            self.readUnconfirmedTempBasalsRecords(through: self.state.currentSequenceNumber)
            self.releaseHeldForUnconfirmedRead()
            let replaced = self.replaceRunningBasal(lastRecord: endRecord) {
                self.state.basalState = .suspended
                self.state.lastSync = Date.now

                guard self.state.basalDose.type != .suspend else {
                    return nil
                }

                let basalDose = UnfinalizedDose(suspendStartTime: max(start, Self.earliestAfter(self.state.basalDose)))
                return (basalDose, NewPumpEvent.suspend(dose: basalDose.toDoseEntry()))
            }
            self.notifyStateDidChange()
            guard replaced else {
                completion(MedtrumConnectError.noActivePatch)
                return
            }

            self.log.info("Delivery suspended for \(duration.minutes) min!")
            completion(nil)
        }
    }

    private func awaitSuspendAnnouncement(after sequenceBefore: Int) -> Int? {
        let deadline = Date.now.addingTimeInterval(Self.suspendAnnouncementWait)
        while true {
            let (running, pastItsEnd, newest, synced) = doseReportLock.withLock { () -> (Bool, Bool, Int, Int) in
                let dose = state.basalDose
                return (
                    dose.type == .tempBasal && !dose.isFinished,
                    now() >= dose.estimatedEndDate,
                    state.currentSequenceNumber,
                    state.syncedSequenceNumber
                )
            }
            guard running else {
                return nil
            }
            if newest > sequenceBefore {
                return newest
            }
            let unread = sequenceBefore > synced ? sequenceBefore : nil
            if pastItsEnd {
                return unread
            }
            guard Date.now < deadline else {
                let known = unread.map { "reading the records up to \($0)" } ?? "no record of the temp basal's end is known"
                log.info("No status announced the suspend within \(Int(Self.suspendAnnouncementWait)) s: \(known)")
                return unread
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    /// How long a suspend command waits for the patch to announce it, a temp basal of ours running - see
    /// `awaitSuspendAnnouncement`
    internal static let suspendAnnouncementWait: TimeInterval = 2

    func resumeDelivery(completion: @escaping ((any Error)?) -> Void) {
        log.info("Resuming delivery...")

        ensureConnectedAndActive { error in
            if let error = error {
                self.log.error("Failed to connect: \(error.localizedDescription)")
                completion(error)
                return
            }

            self.releaseHeldAfterUnconfirmedRead()

            let response = self.link.write(ResumePumpPacket())
            if case let .failure(error) = response {
                self.log.error("Failed to resume delivery: \(error.localizedDescription)")
                completion(error)
                return
            }

            self.log.info("Resumed delivery!")

            var segmentStart: Date?
            var newestRecord: Int?
            if case let .success(data) = response, let answer = data as? ResumePumpPacketResponse,
               let start = answer.basalStartTime
            {
                segmentStart = start
                if let sequence = answer.basalSequence {
                    self.adoptRecordSequence(sequence, from: "Resume")
                    newestRecord = self.state.currentSequenceNumber
                }
                self.noteAnsweredSegment(startingAt: start)
            }

            self.releaseHeldAfterUnconfirmedRead()

            let replaced = self.replaceRunningBasal(lastRecord: newestRecord) {
                self.state.basalState = .active
                self.state.lastSync = Date.now

                guard self.state.basalDose.type == .suspend || self.state.basalDose.type == .tempBasal else {
                    return nil
                }

                var resumedAt = segmentStart.map {
                    self.endOnOurClock(of: self.state.basalDose, patchTime: $0, notAfter: self.now())
                } ?? self.now()
                if self.state.basalDose.type == .suspend {
                    resumedAt = max(resumedAt, Self.earliestResume(after: self.state.basalDose.startDate))
                }

                let tookTempBasalToRun = self.state.basalDose.type == .tempBasal
                let resumeDose = tookTempBasalToRun
                    ? UnfinalizedDose(basalRate: self.state.currentBaseBasalRate, insulinType: self.state.insulinType, startDate: resumedAt)
                    : UnfinalizedDose(resumeStartTime: resumedAt, insulinType: self.state.insulinType)
                if let segmentStart, let paired = self.patchTimePaired(with: resumedAt, endOf: self.state.basalDose, at: segmentStart) {
                    resumeDose.setPumpStartTime(paired)
                }

                return (
                    resumeDose,
                    tookTempBasalToRun ? NewPumpEvent.basal(dose: resumeDose.toDoseEntry()) : NewPumpEvent.resume(dose: resumeDose.toDoseEntry())
                )
            }
            self.notifyStateDidChange()
            guard replaced else {
                completion(MedtrumConnectError.noActivePatch)
                return
            }

            completion(nil)
        }
    }
}
