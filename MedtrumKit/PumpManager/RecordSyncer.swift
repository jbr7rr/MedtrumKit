import Foundation
import LoopKit

enum RecordSyncer {
    static let logger = MedtrumLogger(category: "RecordSyncer")

    enum Trigger: String {
        /// The full sync the loop asks for, before the loop hears back: a few records only
        case loopSync = "loop sync"
        /// After a full sync: the heartbeat's, or the rest of the loop's
        case fullSync = "full sync"
        /// A heartbeat between full syncs, while doses wait on records the patch has written (or on their timeout), or
        /// records it told of are unread
        case awaitingDoses = "awaiting doses"
        /// Right before the patch is stopped: the last chance to read this session's records
        case beforeStop = "before stop"
        /// After a command that ended a temp basal back to back, for the records of the temp basals ended so
        /// (`MedtrumPumpManager.openTempBasalEnds`)
        case tempBasalEnds = "temp basal ends"

        var maxRecords: Int {
            switch self {
            case .loopSync:
                return 3
            case .awaitingDoses,
                 .fullSync:
                return 10
            case .tempBasalEnds:
                return MedtrumPumpManager.tempBasalEndMaxRecords
            case .beforeStop:
                return 50
            }
        }
    }

    /// How far back to go the first time we sync a patch. Without this, adopting a patch that has
    /// been running for days would fetch its entire history one 30s-timeout request at a time.
    private static let initialBacklog = 20

    /// A record that comes back unreadable is asked for once more, then skipped. Two skipped in a row end the run.
    static let maxBadRecordsInARow = 2

    /// A temp basal's record starts on its patch start, to the second
    static let tempBasalStartTolerance: TimeInterval = 1

    /// A bolus's record starts on the start its SetBolus answer gave, to the second
    static let bolusStartTolerance: TimeInterval = 1

    /// Heartbeats can be frequent; while doses wait, read at most this often between full syncs
    private static let awaitingDosesInterval: TimeInterval = .minutes(1)

    /// The before-stop read waits this long for a run in progress - which yields to the stop between two records
    static let beforeStopWait: TimeInterval = 35

    private struct RunState {
        var isRunning = false
        var lastAwaitingDosesRun = Date.distantPast
        var throttledLogged = false
    }

    private enum Begin: Equatable {
        case began
        case running
        /// The heartbeat's, run moments ago - `firstSince`: the first turned away since that run
        case throttled(firstSince: Bool)
    }

    private static let runState = Locked(RunState())

    static func resetForTesting() {
        runState.value = RunState()
    }

    static func whileRunningForTesting(_ body: () -> Void) {
        guard begin(nil) == .began else {
            preconditionFailure("A record sync is running already")
        }
        defer { end() }
        body()
    }

    private static func begin(_ trigger: Trigger?) -> Begin {
        let now = Date.now
        var outcome = Begin.running

        runState.mutate { state in
            guard !state.isRunning else {
                return
            }

            if trigger == .awaitingDoses {
                guard now.timeIntervalSince(state.lastAwaitingDosesRun) >= awaitingDosesInterval else {
                    outcome = .throttled(firstSince: !state.throttledLogged)
                    state.throttledLogged = true
                    return
                }
                state.lastAwaitingDosesRun = now
                state.throttledLogged = false
            }

            state.isRunning = true
            outcome = .began
        }

        return outcome
    }

    static func beginWaiting(_ trigger: Trigger?, timeout: TimeInterval) -> Bool {
        let deadline = Date.now.addingTimeInterval(timeout)

        while begin(trigger) != .began {
            guard Date.now < deadline else {
                return false
            }
            Thread.sleep(forTimeInterval: 0.2)
        }

        return true
    }

    static func end() {
        runState.mutate { $0.isRunning = false }
    }

    static var isRunning: Bool {
        runState.value.isRunning
    }

    static func syncRecords(pumpManager: MedtrumPumpManager, trigger: Trigger = .fullSync, through: Int? = nil) {
        pumpManager.resendUnacknowledgedFinalsIfDue()

        let state = pumpManager.state
        guard !state.patchId.isEmpty, !state.pumpState.isSetup else {
            return
        }

        let began: Begin = trigger == .beforeStop ? (beginWaiting(trigger, timeout: beforeStopWait) ? .began : .running) : begin(trigger)
        switch began {
        case .began:
            break
        case .running:
            logger.debug("Record sync already running, skipping (\(trigger.rawValue))")
            return
        case let .throttled(firstSince):
            if firstSince {
                logger.debug("Record sync ran moments ago, skipping (\(trigger.rawValue)) for up to \(Int(awaitingDosesInterval)) s")
            }
            return
        }
        defer { end() }

        let syncedBefore = state.syncedSequenceNumber
        let currentBefore = state.currentSequenceNumber

        if state.bolusDose != nil {
            logger.debug("Not reading records (\(trigger.rawValue)): a bolus is running")
        } else if trigger != .beforeStop, pumpManager.isCommandActive {
            logger.debug("Not reading records (\(trigger.rawValue)): a command is in flight")
            if trigger == .awaitingDoses {
                runState.mutate { $0.lastAwaitingDosesRun = .distantPast }
            }
        } else if trigger != .beforeStop, let ending = pumpManager.pendingTempBasalEnd, ending.awaitsRecord {
            logger.info(
                "Not reading records (\(trigger.rawValue)): the temp basal of \(ending.dose.startDate) waits for a status to " +
                    "name its record"
            )
            if trigger == .awaitingDoses {
                runState.mutate { $0.lastAwaitingDosesRun = .distantPast }
            }
        } else {
            _ = pumpManager.withCommandLockIfFree {
                finishTempBasalEndInFlight(pumpManager: pumpManager, until: pumpManager.now().addingTimeInterval(
                    MedtrumPumpManager.tempBasalEndReadBudget
                ))
            }
            let failed = readNewRecords(pumpManager: pumpManager, trigger: trigger, through: through)

            if trigger == .tempBasalEnds, let through, state.syncedSequenceNumber >= through, pumpManager.awaitsRecordsWritten {
                logger.info("Reading on past record \(through), for the doses waiting on theirs")
                readNewRecords(pumpManager: pumpManager, trigger: .tempBasalEnds, through: nil)
            }

            if trigger == .awaitingDoses, !failed, let named = pumpManager.newestRecordNamedForAwaitingDose,
               named > currentBefore, named > state.syncedSequenceNumber
            {
                logger.info("Record \(named), named by the answer of a dose waiting on it, was not told of yet: the next heartbeat reads it")
                runState.mutate { $0.lastAwaitingDosesRun = .distantPast }
            }
        }

        pumpManager.recordHistory?.commit()

        pumpManager.settleReleasedBolusBacklogRecord()
        let settled = pumpManager.finalizeOverdueAwaitingDoses()

        if state.syncedSequenceNumber != syncedBefore || settled > 0 {
            pumpManager.notifyStateDidChange()
        }
    }

    static func finalizeOverdueDosesUnread(pumpManager: MedtrumPumpManager) {
        guard begin(nil) == .began else {
            logger.debug("Record sync running, leaving the doses waiting on their record to it")
            return
        }
        defer { end() }

        if pumpManager.finalizeOverdueAwaitingDoses() > 0 {
            pumpManager.notifyStateDidChange()
        }
    }

    @discardableResult private static func readNewRecords(pumpManager: MedtrumPumpManager, trigger: Trigger, through: Int?) -> Bool {
        let state = pumpManager.state
        let current = state.currentSequenceNumber
        let patchId = state.patchId

        guard current > 0 else {
            logger.debug("No record sequence known yet, nothing to sync")
            return false
        }

        if state.syncedSequenceNumber == 0, current > initialBacklog {
            logger.info("First sync of this patch at sequence \(current), starting from the last \(initialBacklog) records")
            state.syncedSequenceNumber = current - initialBacklog
        }

        let synced = state.syncedSequenceNumber
        guard synced < current else {
            logger.debug("Records up to date (sequence \(current))")
            return false
        }

        let last = min(current, synced + trigger.maxRecords, through ?? .max)
        guard synced < last else {
            logger.debug("Records up to \(last) read already")
            return false
        }
        logger.info("Syncing records \(synced + 1)...\(last) (patch is at \(current), \(trigger.rawValue))")

        let store = pumpManager.recordStore
        defer { store.finishedSync() }

        var badInARow = 0

        for sequence in synced + 1 ... last {
            if trigger != .beforeStop, pumpManager.isCommandActive || state.bolusDose != nil {
                logger.info("Stopping at record \(sequence), a command needs the link")
                return false
            }

            guard sequence > state.syncedSequenceNumber else {
                continue
            }

            guard state.patchId == patchId else {
                logger.warning("The patch session changed during the record sync, stopping")
                return false
            }

            store.setStatus(.syncing(sequence: sequence, upTo: last))

            let result = pumpManager.withCommandLockIfFree { () -> ReadResult? in
                guard trigger == .beforeStop || !pumpManager.isCommandActive else {
                    return nil
                }
                guard trigger != .tempBasalEnds else {
                    return readOnce(sequence, patchId: patchId, pumpManager: pumpManager, timeout: MedtrumPumpManager.tempBasalEndRecordTimeout)
                }
                return read(sequence, patchId: patchId, pumpManager: pumpManager)
            }
            guard let result = result ?? nil else {
                logger.info("Stopping at record \(sequence), a command holds the link")
                if trigger == .awaitingDoses {
                    runState.mutate { $0.lastAwaitingDosesRun = .distantPast }
                }
                return false
            }

            guard state.patchId == patchId else {
                logger.warning("The patch session changed while record \(sequence) was read, stopping")
                return false
            }

            switch result {
            case let .linkLost(error):
                logger.warning("Aborting record sync at \(sequence): \(error.errorDescription)")
                store.setStatus(.failed("Aborted at \(sequence): \(error.errorDescription)"))
                return true

            case let .bad(problem) where trigger == .tempBasalEnds:
                logger.warning("Stopping at record \(sequence), unreadable: \(problem)")
                store.setStatus(.failed("Record \(sequence): \(problem)"))
                return true

            case let .bad(problem):
                badInARow += 1
                logger.error("Skipping record \(sequence), unreadable twice (\(badInARow) in a row): \(problem)")
                store.setStatus(.failed("Record \(sequence): \(problem)"))
                pumpManager.noteSkippedRecord(sequence)
                pumpManager.settleOpenTempBasalEndsRead(through: sequence)
                state.syncedSequenceNumber = max(state.syncedSequenceNumber, sequence)

                if badInARow >= maxBadRecordsInARow {
                    logger.error("Giving up on record sync after \(badInARow) bad records in a row")
                    return true
                }

            case let .record(response):
                badInARow = 0
                apply(response, requested: sequence, current: current, patchId: patchId, pumpManager: pumpManager)
            }
        }

        if last < current {
            logger.info("Stopped at \(last), \(current - last) records left for the next sync")
        }

        return false
    }

    static func apply(
        _ response: GetRecordResponse,
        requested: Int,
        current: Int,
        patchId: Data,
        pumpManager: MedtrumPumpManager,
        outcome applied: String? = nil
    ) {
        let isOurs = isSamePatch(response.patchId, patchId.toUInt64())
        if isOurs {
            pumpManager.noteAnsweredBolusRecordTaken(by: response)
        }
        let outcome = applied ?? (isOurs ? pumpManager.reconcile(response) : "not this patch's record")
        log(
            response,
            requested: requested,
            expectedPatchId: patchId.toUInt64(),
            outcome: outcome,
            patchUTCOffset: pumpManager.state.patchUTCOffset,
            to: pumpManager.recordStore
        )
        if isOurs {
            pumpManager.recordHistory?.append(response, patchId: patchId.toUInt64(), outcome: outcome)
        }
        pumpManager.noteRecordRead(response.sequence, requested: requested, isOurs: isOurs)

        let next = cursorAfterReading(reported: response.sequence, requested: requested, current: current)
        if next != response.sequence {
            logger.warning("Record \(requested) came back numbered \(response.sequence), moving the cursor to \(next)")
        }

        let state = pumpManager.state
        guard state.patchId == patchId else {
            return
        }
        pumpManager.settleOpenTempBasalEndsRead(through: next)
        state.syncedSequenceNumber = max(state.syncedSequenceNumber, next)
        pumpManager.settleReleasedBolusBacklogRecord()
    }

    enum ReadResult {
        case record(GetRecordResponse)
        /// The patch answered twice with nothing we can use: an error code, a garbled answer, a record that does not parse
        case bad(String)
        /// No answer: the link is gone or unresponsive
        case linkLost(MedtrumWriteError)
    }

    private static func read(_ sequence: Int, patchId: Data, pumpManager: MedtrumPumpManager) -> ReadResult {
        var result = ReadResult.bad("not read")

        for attempt in 1 ... 2 {
            result = readOnce(sequence, patchId: patchId, pumpManager: pumpManager)

            guard case let .bad(problem) = result else {
                return result
            }
            logger.warning("Record \(sequence) unreadable (attempt \(attempt)): \(problem)")
        }

        return result
    }

    static func readOnce(
        _ sequence: Int,
        patchId: Data,
        pumpManager: MedtrumPumpManager,
        timeout: TimeInterval? = nil
    ) -> ReadResult {
        guard let link = pumpManager.link else {
            return .linkLost(.noManager)
        }

        switch link.write(GetRecordPacket(recordIndex: sequence, patchId: patchId.toUInt64()), timeout: timeout) {
        case let .failure(error):
            switch error {
            case .noManager,
                 .noWriteCharacteristic,
                 .notConnected,
                 .timeout:
                return .linkLost(error)

            case .alreadyRunning,
                 .invalidData,
                 .invalidResponse,
                 .noData:
                return .bad(error.errorDescription)
            }

        case let .success(data):
            guard let response = data as? GetRecordResponse else {
                return .bad("invalid response")
            }

            switch response.record {
            case .invalid:
                return .bad("invalid record header")
            case let .truncated(type, size):
                return .bad("record type \(type) too short to parse (\(size) bytes)")
            case .basal,
                 .bolus,
                 .event,
                 .tdd,
                 .unhandled:
                return .record(response)
            }
        }
    }

    static func isSamePatch(_ recordPatchId: UInt64, _ patchId: UInt64) -> Bool {
        recordPatchId & 0xFFFF == patchId & 0xFFFF
    }

    static func cursorAfterReading(reported: Int, requested: Int, current: Int) -> Int {
        reported > requested && reported <= max(current, requested) ? reported : requested
    }

    // MARK: - Matching

    static func steps(_ units: Double) -> Int {
        Int((units / 0.05).rounded())
    }

    static func isCommandedTempBasal(_ response: SetTempBasalResponse, rate: Double) -> Bool {
        response.basalType == .ABSOLUTE_TEMP && steps(response.basalValue) == steps(rate)
    }

    // MARK: - Fallback

    enum FallbackRule: Equatable {
        /// Every record the patch told of after the dose ended was read, a while after it ended, and none was its
        case noRecord
        /// It waited too long for records that could not be read
        case maximumWait

        var description: String {
            switch self {
            case .noRecord:
                return "no record \(Int(MedtrumPumpManager.awaitingRecordTimeout / 60)) min after it ended, with every record read"
            case .maximumWait:
                return "no record \(Int(MedtrumPumpManager.awaitingRecordMaximumWait / 60)) min after it ended"
            }
        }
    }

    static func fallbackRule(since: Date, caughtUp: Bool, now: Date) -> FallbackRule? {
        let waited = now.timeIntervalSince(since)

        if caughtUp, waited >= MedtrumPumpManager.awaitingRecordTimeout {
            return .noRecord
        }

        if waited >= MedtrumPumpManager.awaitingRecordMaximumWait {
            return .maximumWait
        }

        return nil
    }
}
