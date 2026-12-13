import Foundation
import LoopKit

/// Stands in for the host: records what the pump manager tells it, and answers event batches the way
/// the test asks - acknowledged straight away by default, failed, or held until `releaseHeldBatches`.
///
/// Each awaited call does its work on `queue`, as a host hops onto its own queue (iAPS's `processQueue`): work put on
/// `queue` holds up the calls behind it. The manager awaits each call before making the next, so a held batch holds
/// up every call after it. Status updates and device log entries arrive on whatever thread sent them - so everything
/// is behind one lock.
///
/// Conforms in an extension: `PersistedAlertStore` is on the main actor, and a conformance on the class itself would put
/// all of it there.
final class FakePumpManagerDelegate {
    struct Batch {
        let events: [NewPumpEvent]
        let lastReconciliation: Date?
        let replacePendingEvents: Bool
        /// The state the host had saved when the batch arrived: what an app killed right after storing it restarts from
        let savedState: PumpManager.RawStateValue?
        /// The host stored it: it answered it with no error, or holds it still
        var stored = true
    }

    struct StatusUpdate {
        let status: PumpManagerStatus
        let oldStatus: PumpManagerStatus
    }

    struct ReservoirRead {
        let units: Double
        let date: Date
    }

    struct LogEntry {
        let type: DeviceLogEntryType
        let message: String
    }

    enum BatchReply {
        case acknowledge
        case fail(Error)
        /// Return only on `releaseHeldBatches`
        case hold
    }

    /// A batch held: the call returns once it is released - released before the call waits, it returns at once
    private final class HeldBatch {
        let batch: Int
        let manager: ObjectIdentifier
        var continuation: CheckedContinuation<Void, Error>?
        var outcome: Result<Void, Error>?

        init(batch: Int, manager: ObjectIdentifier) {
            self.batch = batch
            self.manager = manager
        }
    }

    let queue = DispatchQueue(label: "com.nightscout.MedtrumKitTests.fakeDelegate")

    private let lock = NSLock()
    private var recordedBatches: [Batch] = []
    private var heldBatches: [HeldBatch] = []
    private var reply: BatchReply = .acknowledge
    private var recordedStateUpdates = 0
    private var lastSavedState: PumpManager.RawStateValue?
    /// Every state handed over, and how many batches had arrived by then
    private var stateSaves: [(state: PumpManager.RawStateValue, batchesBefore: Int)] = []
    private var recordedStatusUpdates: [StatusUpdate] = []
    private var recordedErrors: [PumpManagerError] = []
    private var recordedReservoirReads: [ReservoirRead] = []
    private var recordedAlerts: [Alert] = []
    private var recordedRetractions: [Alert.Identifier] = []
    private var recordedAlertActions: [AlertAction] = []
    private var recordedLogEntries: [LogEntry] = []
    private var recordedCalls: [Call] = []
    private var recordedHeartbeats = 0
    private var afterSaving: ((PumpManager.RawStateValue) -> Void)?

    // MARK: Steering

    var batchReply: BatchReply {
        get { lock.withLock { reply } }
        set { lock.withLock { reply = newValue } }
    }

    /// Answers every held batch: stored, or not with `error`
    func releaseHeldBatches(error: Error? = nil) {
        let outcome: Result<Void, Error> = error.map { .failure($0) } ?? .success(())
        let waiting = lock.withLock { () -> [(CheckedContinuation<Void, Error>, Result<Void, Error>)] in
            defer { heldBatches = [] }
            if error != nil {
                for held in heldBatches {
                    recordedBatches[held.batch].stored = false
                }
            }
            return heldBatches.compactMap { held in
                guard let continuation = held.continuation else {
                    held.outcome = outcome
                    return nil
                }
                return (continuation, outcome)
            }
        }

        for (continuation, outcome) in waiting {
            continuation.resume(with: outcome)
        }
    }

    deinit {
        // Not left waiting for good: a manager's calls behind a held batch end with the test
        for held in heldBatches {
            held.continuation?.resume(throwing: CancellationError())
        }
    }

    // MARK: What happened

    var batches: [Batch] {
        lock.withLock { recordedBatches }
    }

    /// The batches the host had stored when it saved `saved`, the last time it did - and the one that came with it: what an
    /// app killed right after storing it, and restarted from `saved`, left the host with. Nil, it never saved that state.
    func batchesStored(savingState saved: PumpManager.RawStateValue) -> [LoopOrderingChecker.Batch]? {
        let (saves, all) = lock.withLock { (stateSaves, recordedBatches) }
        let isSaved = { (state: PumpManager.RawStateValue?) -> Bool in
            state.map { NSDictionary(dictionary: $0).isEqual(to: saved) } ?? false
        }
        guard var stored = saves.last(where: { isSaved($0.state) })?.batchesBefore else {
            return nil
        }
        if stored < all.count, isSaved(all[stored].savedState) {
            stored += 1
        }
        return all.prefix(stored).map {
            LoopOrderingChecker.Batch(events: $0.events, replacePendingEvents: $0.replacePendingEvents, stored: $0.stored)
        }
    }

    /// The batches as the Loop-ordering checker takes them
    var hostBatches: [LoopOrderingChecker.Batch] {
        batches.map { LoopOrderingChecker.Batch(events: $0.events, replacePendingEvents: $0.replacePendingEvents, stored: $0.stored) }
    }

    var heldBatchCount: Int {
        lock.withLock { heldBatches.count }
    }

    /// `pumpManager` waits on a batch held: none of its calls after it arrive until it is released
    func holdsBatch(of pumpManager: PumpManager) -> Bool {
        let manager = ObjectIdentifier(pumpManager)
        return lock.withLock { heldBatches.contains { $0.manager == manager } }
    }

    var stateUpdates: Int {
        lock.withLock { recordedStateUpdates }
    }

    /// The raw state handed over by the last `pumpManagerDidUpdateState`, as the host saves it
    var savedState: PumpManager.RawStateValue? {
        lock.withLock { lastSavedState }
    }

    /// Every raw state handed over so far, oldest first
    var savedStates: [PumpManager.RawStateValue] {
        lock.withLock { stateSaves.map(\.state) }
    }

    var statusUpdates: [StatusUpdate] {
        lock.withLock { recordedStatusUpdates }
    }

    var errors: [PumpManagerError] {
        lock.withLock { recordedErrors }
    }

    var reservoirReads: [ReservoirRead] {
        lock.withLock { recordedReservoirReads }
    }

    var alerts: [Alert] {
        lock.withLock { recordedAlerts }
    }

    /// Every alert retracted, by its identifier, in order
    var retractedAlerts: [Alert.Identifier] {
        lock.withLock { recordedRetractions }
    }

    /// An alert issued or retracted
    enum AlertAction: Equatable {
        case issued(Alert.Identifier)
        case retracted(Alert.Identifier)
    }

    /// Every alert issued and retracted, in the order they came
    var alertActions: [AlertAction] {
        lock.withLock { recordedAlertActions }
    }

    /// An awaited call, as the host took it
    enum Call: Equatable {
        case stateSaved
        /// The batch, by its index in `batches`
        case batch(Int)
        case alertIssued(Alert.Identifier)
        case alertRetracted(Alert.Identifier)
        case error
        case reservoir
        case heartbeat
    }

    /// Every awaited call, in the order the host took them
    var calls: [Call] {
        lock.withLock { recordedCalls }
    }

    var logEntries: [LogEntry] {
        lock.withLock { recordedLogEntries }
    }

    var heartbeats: Int {
        lock.withLock { recordedHeartbeats }
    }

    // MARK: PumpManagerDelegate

    /// `body` on `queue`, as a host does its work
    private func onQueue<T>(_ body: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: body())
            }
        }
    }

    func pumpManager(
        _ pumpManager: PumpManager,
        hasNewPumpEvents events: [NewPumpEvent],
        lastReconciliation: Date?,
        replacePendingEvents: Bool
    ) async throws {
        let manager = ObjectIdentifier(pumpManager)
        let (reply, held) = await onQueue { () -> (BatchReply, HeldBatch?) in
            self.lock.withLock {
                var stored = true
                if case .fail = self.reply {
                    stored = false
                }
                self.recordedBatches.append(Batch(
                    events: events,
                    lastReconciliation: lastReconciliation,
                    replacePendingEvents: replacePendingEvents,
                    savedState: self.lastSavedState,
                    stored: stored
                ))
                self.recordedCalls.append(.batch(self.recordedBatches.count - 1))

                guard case .hold = self.reply else {
                    return (self.reply, nil)
                }
                let held = HeldBatch(batch: self.recordedBatches.count - 1, manager: manager)
                self.heldBatches.append(held)
                return (self.reply, held)
            }
        }

        switch reply {
        case .acknowledge:
            return
        case let .fail(error):
            throw error
        case .hold:
            guard let held else {
                return
            }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let outcome = lock.withLock { () -> Result<Void, Error>? in
                    guard let outcome = held.outcome else {
                        held.continuation = continuation
                        return nil
                    }
                    return outcome
                }
                if let outcome {
                    continuation.resume(with: outcome)
                }
            }
        }
    }

    private struct FakeReservoirValue: ReservoirValue {
        let startDate: Date
        let unitVolume: Double
    }

    func pumpManager(
        _: PumpManager,
        didReadReservoirValue units: Double,
        at date: Date
    ) async throws -> (newValue: ReservoirValue, lastValue: ReservoirValue?, areStoredValuesContinuous: Bool) {
        await onQueue {
            self.lock.withLock {
                self.recordedReservoirReads.append(ReservoirRead(units: units, date: date))
                self.recordedCalls.append(.reservoir)
            }
        }

        return (newValue: FakeReservoirValue(startDate: date, unitVolume: units), lastValue: nil, areStoredValuesContinuous: true)
    }

    func pumpManagerDidUpdateState(_ pumpManager: PumpManager) async {
        await onQueue {
            self.saveState(of: pumpManager)
        }
    }

    /// What `pumpManagerDidUpdateState` does on `queue`: the state read and saved, then `afterSavingState`
    func saveState(of pumpManager: PumpManager) {
        let rawState = pumpManager.rawState
        let afterSaving = lock.withLock { () -> ((PumpManager.RawStateValue) -> Void)? in
            recordedStateUpdates += 1
            lastSavedState = rawState
            stateSaves.append((rawState, recordedBatches.count))
            recordedCalls.append(.stateSaved)
            return afterSaving
        }
        // What the host does after it saved it - iAPS logs it, and tells of the pump's status - held up, say
        afterSaving?(rawState)
    }

    /// Runs on `queue` each time the state was saved, before `pumpManagerDidUpdateState` returns
    var afterSavingState: ((PumpManager.RawStateValue) -> Void)? {
        get { lock.withLock { afterSaving } }
        set { lock.withLock { afterSaving = newValue } }
    }

    func pumpManager(_: PumpManager, didUpdate status: PumpManagerStatus, oldStatus: PumpManagerStatus) {
        lock.withLock {
            recordedStatusUpdates.append(StatusUpdate(status: status, oldStatus: oldStatus))
        }
    }

    func pumpManager(_: PumpManager, didError error: PumpManagerError) async {
        await onQueue {
            self.lock.withLock {
                self.recordedErrors.append(error)
                self.recordedCalls.append(.error)
            }
        }
    }

    func pumpManagerBLEHeartbeatDidFire(_: PumpManager) async {
        await onQueue {
            self.lock.withLock {
                self.recordedHeartbeats += 1
                self.recordedCalls.append(.heartbeat)
            }
        }
    }

    func pumpManagerMustProvideBLEHeartbeat(_: PumpManager) async -> Bool {
        false
    }

    func pumpManagerWantsDeletion(_: PumpManager) async {}

    func pumpManagerPumpWasReplaced(_: PumpManager) async {}

    func pumpManager(_: PumpManager, didUpdatePumpRecordsBasalProfileStartEvents _: Bool) async {}

    func pumpManager(_: PumpManager, didAdjustPumpClockBy _: TimeInterval) async {}

    func pumpManager(_: PumpManager, didRequestBasalRateScheduleChange _: BasalRateSchedule) async throws {}

    func startDateToFilterNewPumpEvents(for _: PumpManager) async -> Date {
        Date.distantPast
    }

    var detectedSystemTimeOffset: TimeInterval {
        0
    }

    var automaticDosingEnabled: Bool {
        true
    }

    var automatedTreatmentState: AutomatedTreatmentState? {
        nil
    }

    // MARK: DeviceManagerDelegate

    func deviceManager(
        _: DeviceManager,
        logEventForDeviceIdentifier _: String?,
        type: DeviceLogEntryType,
        message: String,
        completion: ((Error?) -> Void)?
    ) {
        lock.withLock {
            recordedLogEntries.append(LogEntry(type: type, message: message))
        }

        completion?(nil)
    }

    // MARK: AlertIssuer

    /// Not on the main actor, as a host on the dosing path keeps it: the order of the calls is the manager's
    nonisolated func issueAlert(_ alert: Alert) async {
        await onQueue {
            self.lock.withLock {
                self.recordedAlerts.append(alert)
                self.recordedAlertActions.append(.issued(alert.identifier))
                self.recordedCalls.append(.alertIssued(alert.identifier))
            }
        }
    }

    nonisolated func retractAlert(identifier: Alert.Identifier) async {
        await onQueue {
            self.lock.withLock {
                self.recordedRetractions.append(identifier)
                self.recordedAlertActions.append(.retracted(identifier))
                self.recordedCalls.append(.alertRetracted(identifier))
            }
        }
    }

    // MARK: PersistedAlertStore

    func doesIssuedAlertExist(identifier _: Alert.Identifier) async throws -> Bool {
        false
    }

    func lookupAllUnretracted(managerIdentifier _: String) async throws -> [PersistedAlert] {
        []
    }

    func lookupAllUnacknowledgedUnretracted(managerIdentifier _: String) async throws -> [PersistedAlert] {
        []
    }

    func recordRetractedAlert(_: Alert, at _: Date) async throws {}
}

extension FakePumpManagerDelegate: PumpManagerDelegate {}
