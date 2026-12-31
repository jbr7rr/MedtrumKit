import Foundation

public extension MedtrumPumpManager {
    func ensureCurrentPumpData(completion: ((Date?) -> Void)?) {
        reportBolusFromLastRun()
        resendUnacknowledgedFinalsIfDue()

        let age = Date.now.timeIntervalSince(state.lastSync)

        guard let activatedAt = state.patchActivatedAt,
              age > Self.loopSyncFreshnessInterval ||
              Date.now.timeIntervalSince(activatedAt) < .minutes(4) ||
              isRunningBolusOverdue
        else {
            log.info("Skipping status update -> data is fresh or not active: \(Int(age)) sec")
            // Nil tells the host there was no contact: with a patch running, fresh data has the date of its last sync
            let isRunning = state.patchActivatedAt != nil && !state.pumpState.isSetup && !state.stoppedWithNoSession
            completion?(isRunning ? state.lastSync : nil)
            return
        }

        guard !state.pumpState.isSetup else {
            log.error("(ensureCurrentPumpData) patch not in active state yet")
            completion?(nil)
            return
        }

        guard !state.stoppedWithNoSession else {
            log.info("(ensureCurrentPumpData) patch session ended, nothing to sync: \(state.pumpState.description)")
            completion?(nil)
            return
        }

        syncPumpData { syncedAt in
            if syncedAt == nil {
                RecordSyncer.finalizeOverdueDosesUnread(pumpManager: self)
            }
            completion?(syncedAt)
        }
    }

    func syncPumpData(completion: ((Date?) -> Void)?) {
        log.info("Sync pump data")

        #if targetEnvironment(simulator)
            pumpDelegate.notify { delegate in
                self.state.reservoir = Double(Int.random(in: 10 ..< 200))
                if self.state.initialReservoir == nil {
                    self.state.initialReservoir = self.state.reservoir
                }

                _ = try? await delegate?.pumpManager(self, didReadReservoirValue: self.state.reservoir, at: Date.now)

                self.state.lastSync = Date.now
                self.notifyStateDidChange()

                completion?(nil)
            }
            return
        #endif

        let waiting = loopBeginsWaiting()
        ensureConnectedAndActive(isCommand: false) { error in
            if let error = error {
                self.log.error("Failed to connect: \(error.localizedDescription)")
                self.loopHearsBack(waiting, nil, completion)
                return
            }

            guard let syncResult = self.betweenCommands({ self.link.write(SynchronizePacket()) }) else {
                self.loopHearsBack(waiting, nil, completion)
                return
            }
            StateSyncer.fetchPatchTimeIfStale(pumpManager: self)

            switch syncResult {
            case let .failure(error):
                self.log.error("Failed to write: \(error.localizedDescription)")
                self.loopHearsBack(waiting, nil, completion)
                return

            case let .success(data):
                guard let syncResponse = data as? SynchronizePacketResponse else {
                    self.log.error("Invalid response data...")
                    self.loopHearsBack(waiting, nil, completion)
                    return
                }

                do {
                    self.log.info("Manual sync: \(String(data: try JSONEncoder().encode(syncResponse), encoding: .utf8) ?? "")")
                } catch {
                    self.log.warning("State update: Failed to encode JSON")
                }

                StateSyncer.sync(
                    syncResponse: syncResponse,
                    state: self.state,
                    pumpManager: self,
                    duringReconnect: false,
                    fullSync: true
                )

                RecordSyncer.syncRecords(pumpManager: self, trigger: .loopSync)

                self.loopHearsBack(waiting, Date.now, completion)

                if self.state.syncedSequenceNumber < self.state.currentSequenceNumber {
                    RecordSyncer.syncRecords(pumpManager: self, trigger: .fullSync)
                }
            }
        }
    }

    internal enum HeartbeatSync {
        /// A full status, then the records
        case full
        /// The records doses are waiting on only
        case records
    }

    internal func heartbeatSync() -> HeartbeatSync? {
        if let ending = pendingTempBasalEnd {
            guard ending.awaitsRecord, state.bolusState == .noBolus else {
                log.debug("Skipping sync, the records of the temp basal of \(ending.dose.startDate) are being read")
                return nil
            }
            log.info("Asking for a full status: it names the record of the temp basal of \(ending.dose.startDate) that ended")
            return .full
        }

        let age = Date.now.timeIntervalSince(max(state.lastSync, previousPatchsFullStatusAt.value))
        let isBolusOverdue = isRunningBolusOverdue
        let isFullSyncDue = age > Self.heartbeatSyncFreshnessInterval ||
            (isBolusOverdue && age > Self.overdueBolusSyncInterval)

        guard isFullSyncDue || hasPendingRecordWork else {
            return nil
        }

        guard state.bolusState == .noBolus || (isBolusOverdue && isFullSyncDue) else {
            log.debug("Skipping sync, pump is currently bolusing")
            return nil
        }

        return isFullSyncDue ? .full : .records
    }

    internal func noteStatusOfThePreviousPatch(at receivedAt: Date) {
        previousPatchsFullStatusAt.value = receivedAt
    }

    internal var isRunningBolusOverdue: Bool {
        guard let doseEntry = state.bolusDose else {
            return false
        }
        let running = doseEntry.snapshot
        return !running.isFinished && now() >= doseEntry.deliveryDeadline(of: running)
    }
}
