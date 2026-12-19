import Foundation

extension RecordSyncer {
    static func finishTempBasalEnd(pumpManager: MedtrumPumpManager) {
        guard let ending = pumpManager.pendingTempBasalEnd else {
            return
        }
        if pumpManager.readsTempBasalEndAfterBolus(ending) {
            return
        }
        guard mayRead(ending, pumpManager: pumpManager) else {
            return
        }

        guard beginWaiting(nil, timeout: beforeStopWait) else {
            _ = pumpManager.settleTempBasalEnd(ending, records: [], unread: "a record sync held the link")
            return
        }
        defer { end() }

        finishTempBasalEndInFlight(
            pumpManager: pumpManager,
            until: pumpManager.now().addingTimeInterval(MedtrumPumpManager.tempBasalEndReadBudget)
        )
    }

    static func finishTempBasalEnd(pumpManager: MedtrumPumpManager, inCommandUntil deadline: Date) {
        guard let ending = pumpManager.pendingTempBasalEnd, mayRead(ending, pumpManager: pumpManager) else {
            return
        }

        let wait = min(inCommandRunWait, max(0, deadline.timeIntervalSince(pumpManager.now())))
        guard beginWaiting(nil, timeout: wait) else {
            _ = pumpManager.settleTempBasalEnd(ending, records: [], unread: "a record sync was running")
            return
        }
        defer { end() }

        finishTempBasalEndInFlight(pumpManager: pumpManager, until: deadline)
    }

    /// How long a command's read waits for a run in progress to stop - the loop's own sync, say, that its follow-up
    /// started just before
    static let inCommandRunWait: TimeInterval = 1.5

    static func wouldRead(_ ending: MedtrumPumpManager.TempBasalEnd, pumpManager: MedtrumPumpManager) -> Bool {
        pumpManager.lastRecordToRead(for: ending) != nil && pumpManager.state.bolusDose == nil
    }

    private static func mayRead(_ ending: MedtrumPumpManager.TempBasalEnd, pumpManager: MedtrumPumpManager) -> Bool {
        guard !ending.awaitsRecord else {
            logger.debug("The records of the temp basal of \(ending.dose.startDate) are read once a status names its last")
            return false
        }
        guard wouldRead(ending, pumpManager: pumpManager) else {
            _ = pumpManager.settleTempBasalEnd(
                ending,
                records: [],
                unread: pumpManager.lastRecordToRead(for: ending) == nil ? "no record of its end is known" : "a bolus is running"
            )
            return false
        }
        return true
    }

    static func finishTempBasalEndInFlight(pumpManager: MedtrumPumpManager, until deadline: Date) {
        guard let ending = pumpManager.pendingTempBasalEnd, !ending.awaitsRecord else {
            return
        }
        pumpManager.noteTempBasalEndReadBegins(ending)

        let state = pumpManager.state
        let patchId = state.patchId
        let store = pumpManager.recordStore
        var records: [GetRecordResponse] = []
        var unread: String?

        let suspendedDeadline = max(
            deadline,
            pumpManager.now().addingTimeInterval(MedtrumPumpManager.tempBasalEndSuspendedReadBudget)
        )

        if let last = pumpManager.lastRecordToRead(for: ending), !patchId.isEmpty {
            let first = state.syncedSequenceNumber + 1

            if last < first {
                unread = "its record \(last) was read before it ended"
            } else if last - first >= MedtrumPumpManager.tempBasalEndMaxRecords {
                unread = "records \(first)...\(last) are too many to read now"
            } else {
                logger.info("Reading records \(first)...\(last), of the temp basal of \(ending.dose.startDate) that ended")

                reading: for sequence in first ... last {
                    let longer = pumpManager.readsLongerAsTempBasalEnds
                    let left = (longer ? suspendedDeadline : deadline).timeIntervalSince(pumpManager.now())
                    guard left >= MedtrumPumpManager.tempBasalEndRecordReadMinimum else {
                        let budget = longer ? MedtrumPumpManager.tempBasalEndSuspendedReadBudget : MedtrumPumpManager.tempBasalEndReadBudget
                        unread = "the \(Int(budget)) s to read them ran out at \(sequence)"
                        break reading
                    }

                    store.setStatus(.syncing(sequence: sequence, upTo: last))

                    let timeout = min(left, MedtrumPumpManager.tempBasalEndRecordTimeout)
                    switch readOnce(sequence, patchId: patchId, pumpManager: pumpManager, timeout: timeout) {
                    case let .record(response):
                        guard response.sequence == sequence, isSamePatch(response.patchId, patchId.toUInt64()) else {
                            unread = "record \(sequence) came back as \(response.sequence) of patch \(response.patchId)"
                            break reading
                        }
                        records.append(response)

                        if sequence < last, pumpManager.settlesTempBasalEnd(ending, records: records) {
                            logger.info(
                                "Record(s) up to \(sequence) settle the temp basal of \(ending.dose.startDate), " +
                                    "\(sequence + 1)...\(last) are left to the sync"
                            )
                            break reading
                        }

                    case let .bad(problem):
                        unread = "record \(sequence): \(problem)"
                        break reading

                    case let .linkLost(error):
                        unread = "record \(sequence): \(error.errorDescription)"
                        break reading
                    }
                }

                if let unread {
                    logger.warning("Stopped reading the records of the temp basal of \(ending.dose.startDate): \(unread)")
                    store.setStatus(.failed(unread))
                }
            }
        } else {
            unread = "no record of its end is known"
        }

        guard state.patchId == patchId else {
            logger.warning("The patch session changed while the records of the temp basal of \(ending.dose.startDate) were read")
            _ = pumpManager.settleTempBasalEnd(ending, records: [], unread: "the patch session changed while they were read")
            return
        }

        let outcomes = pumpManager.settleTempBasalEnd(ending, records: records, unread: unread)
        defer { pumpManager.recordHistory?.commit() }

        for response in records {
            apply(
                response,
                requested: response.sequence,
                current: state.currentSequenceNumber,
                patchId: patchId,
                pumpManager: pumpManager,
                outcome: outcomes[response.sequence]
            )
        }
        if !records.isEmpty, unread == nil {
            store.finishedSync()
        }
    }

    static func readInCommand(pumpManager: MedtrumPumpManager, through last: Int, until deadline: Date, of what: String) {
        let state = pumpManager.state
        let patchId = state.patchId
        let first = state.syncedSequenceNumber + 1
        guard !patchId.isEmpty, first <= last else {
            return
        }
        guard last - first < MedtrumPumpManager.tempBasalEndMaxRecords else {
            logger.info("Records \(first)...\(last) are too many to read in the command, of \(what): left to the sync")
            return
        }

        if let ending = pumpManager.pendingTempBasalEnd, ending.awaitsRecord {
            logger.info(
                "The temp basal of \(ending.dose.startDate) waits for a status to name its record: the records of \(what) " +
                    "are left to the sync"
            )
            return
        }

        let wait = min(inCommandRunWait, max(0, deadline.timeIntervalSince(pumpManager.now())))
        guard beginWaiting(nil, timeout: wait) else {
            logger.warning("A record sync was running: the records of \(what) are left to the next")
            return
        }
        defer { end() }

        logger.info("Reading records \(first)...\(last) in the command, of \(what)")
        let store = pumpManager.recordStore
        var unread: String?
        defer { pumpManager.recordHistory?.commit() }

        reading: for sequence in first ... last {
            guard sequence > state.syncedSequenceNumber else {
                continue
            }
            let left = deadline.timeIntervalSince(pumpManager.now())
            guard left >= MedtrumPumpManager.tempBasalEndRecordReadMinimum else {
                unread = "the \(Int(MedtrumPumpManager.tempBasalEndReadBudget)) s to read them ran out at \(sequence)"
                break reading
            }

            store.setStatus(.syncing(sequence: sequence, upTo: last))
            let timeout = min(left, MedtrumPumpManager.tempBasalEndRecordTimeout)
            switch readOnce(sequence, patchId: patchId, pumpManager: pumpManager, timeout: timeout) {
            case let .record(response):
                guard state.patchId == patchId else {
                    unread = "the patch session changed while record \(sequence) was read"
                    break reading
                }
                apply(response, requested: sequence, current: state.currentSequenceNumber, patchId: patchId, pumpManager: pumpManager)

            case let .bad(problem):
                unread = "record \(sequence): \(problem)"
                break reading

            case let .linkLost(error):
                unread = "record \(sequence): \(error.errorDescription)"
                break reading
            }
        }

        if let unread {
            logger.warning("Stopped reading the records of \(what): \(unread) - left to the sync")
            store.setStatus(.failed(unread))
        } else {
            store.finishedSync()
        }
    }
}
