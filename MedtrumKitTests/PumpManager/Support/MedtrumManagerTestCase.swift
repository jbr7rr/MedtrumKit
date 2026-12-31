import LoopKit
@testable import MedtrumKit
import XCTest

class MedtrumManagerTestCase: XCTestCase {
    static let minute: TimeInterval = 60
    static let hour: TimeInterval = 3600

    private(set) var link: FakeMedtrumLink!
    private(set) var delegate: FakePumpManagerDelegate!
    private(set) var pumpManager: MedtrumPumpManager!

    private var earlierHosts: [[LoopOrderingChecker.Batch]] = []
    private var storedBeforeRestart: [LoopOrderingChecker.Batch]?

    var checksLoopOrdering = true
    var checksIAPSRules = true

    var hostSuspendedSince: Date?

    let clockOffset = Locked<TimeInterval>(0)
    let uptimeOffset = Locked<TimeInterval>(0)
    var freezesManagerClock = false

    override func setUp() {
        super.setUp()

        RecordSyncer.resetForTesting()
        link = FakeMedtrumLink()
        delegate = FakePumpManagerDelegate()
    }

    override func tearDown() {
        if checksLoopOrdering || checksIAPSRules {
            let rules = checksLoopOrdering ? nil : LoopOrderingChecker.iAPSRules
            let delivering = pumpManager.map { manager in
                manager.state.basalDose.type != .suspend && manager.state.basalState != .suspended &&
                    !manager.state.patchSessionEnded
            }
            for batches in earlierHosts {
                assertLoopOrdering(batches, rules: rules)
            }
            assertLoopOrdering(delegate?.hostBatches ?? [], delivering: delivering, rules: rules)
            if let storedBeforeRestart {
                assertLoopOrdering(storedBeforeRestart + (delegate?.hostBatches ?? []), delivering: delivering, rules: rules)
            }
        }
        earlierHosts = []
        storedBeforeRestart = nil
        hostSuspendedSince = nil

        XCTAssertEqual(link.unscriptedWrites, [], "Commands were sent that the scenario has no answer for")
        XCTAssertEqual(link.unusedAnswers, 0, "Answers were scripted that nothing asked for")

        pumpManager?.stopBackgroundReads()
        for earlier in earlierManagers {
            earlier.value?.stopBackgroundReads()
        }
        earlierManagers = []

        pumpManager = nil
        delegate = nil
        link = nil
        recordHistory = nil

        super.tearDown()
    }

    // MARK: Setup

    private(set) var recordHistory: PatchRecordHistory?

    @discardableResult func keepRecordHistory(coalesceDelay: TimeInterval = 0) -> PatchRecordHistory {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MedtrumKitTests-records-\(UUID().uuidString)")
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        let history = PatchRecordHistory(directory: directory, coalesceDelay: coalesceDelay)
        recordHistory = history
        return history
    }

    private var earlierManagers: [Weak] = []

    final class Weak {
        weak var value: MedtrumPumpManager?
        init(_ value: MedtrumPumpManager?) { self.value = value }
    }

    @discardableResult func makeManager(_ state: MedtrumPumpState) -> MedtrumPumpManager {
        if let pumpManager = self.pumpManager {
            earlierManagers.append(Weak(pumpManager))
        }
        let pumpManager = MedtrumPumpManager(state: state, link: link, recordHistory: recordHistory)
        pumpManager.openTempBasalEndReadDelay = 0
        let clockOffset = clockOffset
        let frozenAt = freezesManagerClock ? Date.now : nil
        pumpManager.now = { (frozenAt ?? Date.now).addingTimeInterval(clockOffset.value) }
        let uptimeOffset = uptimeOffset
        pumpManager.uptime = { TimeInterval.continuousUptime + uptimeOffset.value }
        pumpManager.pumpManagerDelegate = delegate
        self.pumpManager = pumpManager
        return pumpManager
    }

    @discardableResult func restart(from saved: PumpManager.RawStateValue?) throws -> MedtrumPumpManager {
        let raw = try XCTUnwrap(saved, "the host has no state")
        let data = try PropertyListSerialization.data(fromPropertyList: raw, format: .binary, options: 0)
        let decoded = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])

        pumpManager?.stopBackgroundReads()
        earlierHosts.append(delegate.hostBatches)
        storedBeforeRestart = (storedBeforeRestart ?? []) + (delegate.batchesStored(savingState: raw) ?? delegate.hostBatches)
        delegate = FakePumpManagerDelegate()
        return makeManager(MedtrumPumpState(rawValue: decoded))
    }

    func assertLoopOrdering(
        _ batches: [LoopOrderingChecker.Batch],
        delivering: Bool? = nil,
        rules: Set<Int>? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for violation in LoopOrderingChecker.violations(in: batches, suspendedSince: hostSuspendedSince, delivering: delivering)
            where rules?.contains(violation.rule) ?? true
        {
            XCTFail("Loop ordering: \(violation)", file: file, line: line)
        }
    }

    func activePatchState(patchId: UInt64, scheduledRate: Double, sequence: Int, reservoir: Double) -> MedtrumPumpState {
        let state = MedtrumPumpState(nil)
        let now = Date.now

        state.isOnboarded = true
        state.pumpState = .active
        state.patchSessionEnded = false
        state.isConnected = true
        state.patchId = patchId.toData(length: 4)
        state.patchActivatedAt = now.addingTimeInterval(-24 * Self.hour)
        state.basalSchedule = BasalSchedule(entries: [RepeatingScheduleValue(startTime: 0, value: scheduledRate)])
        state.basalDose = UnfinalizedDose(basalRate: scheduledRate, insulinType: nil, startDate: now.addingTimeInterval(-Self.hour))
        state.basalState = .active
        state.currentSequenceNumber = sequence
        state.syncedSequenceNumber = sequence
        state.reservoir = reservoir
        state.initialReservoir = 200
        state.lastSync = now.addingTimeInterval(-Self.minute)
        state.pumpTime = now
        state.pumpTimeSyncedAt = now

        return state
    }

    func runningTempBasal(rate: Double, startedAgo: TimeInterval, duration: TimeInterval, pumpStartTime: Date? = nil) -> UnfinalizedDose {
        let start = Date.now.addingTimeInterval(-startedAgo)

        var raw = UnfinalizedDose(tempRate: rate, duration: duration, insulinType: nil, automatic: true).rawValue
        raw["startDate"] = start
        raw["estimatedEndDate"] = start.addingTimeInterval(duration)
        raw["pumpStartTime"] = pumpStartTime
        raw["sentAt"] = start

        guard let dose = UnfinalizedDose(rawValue: raw) else {
            preconditionFailure("Temp basal raw value does not round-trip")
        }
        return dose
    }

    func alignPatchClock(_ state: MedtrumPumpState, patchTime: Date) {
        state.pumpTime = patchTime
        state.pumpTimeSyncedAt = Date.now
    }

    static func patchTime(_ seconds: UInt64) -> Date {
        Date.fromMedtrumSeconds(seconds)
    }

    // MARK: Driving

    func advanceClock(by interval: TimeInterval) {
        clockOffset.mutate { $0 += interval }
        uptimeOffset.mutate { $0 += interval }
    }

    func changeWallClock(by interval: TimeInterval) {
        clockOffset.mutate { $0 += interval }
    }

    func syncRecords(_ trigger: RecordSyncer.Trigger = .fullSync) {
        link.onQueue {
            RecordSyncer.syncRecords(pumpManager: self.pumpManager, trigger: trigger)
        }
        settle()
    }

    func confirmRecordSequence() {
        let state = pumpManager.state
        let storage = UInt64(state.currentSequenceNumber).toData(length: 2) + (state.patchId.toUInt64() & 0xFFFF).toData(length: 2)
        link.notify("200001" + storage.hexEncodedString())
        settle()
    }

    func commandSuspend(duration: TimeInterval = 30 * MedtrumManagerTestCase.minute) -> Error? {
        let outcome: Error?? = completion(of: "suspendDelivery") { done in
            self.pumpManager.suspendPatch(duration: duration, completion: done)
        }
        return outcome ?? nil
    }

    func commandResume() -> Error? {
        let outcome: Error?? = completion(of: "resumeDelivery") { done in
            self.pumpManager.resumeDelivery(completion: done)
        }
        return outcome ?? nil
    }

    func commandBolus(
        _ units: Double,
        activationType: BolusActivationType = .manualNoRecommendation,
        timeout: TimeInterval = 5
    ) -> PumpManagerError? {
        let outcome: PumpManagerError?? = completion(of: "enactBolus", timeout: timeout) { done in
            self.pumpManager.enactBolus(doseId: UUID(), units: units, activationType: activationType, completion: done)
        }
        return outcome ?? nil
    }

    func commandCancelBolus() -> PumpManagerResult<DoseEntry?>? {
        completion(of: "cancelBolus") { done in
            self.pumpManager.cancelBolus(completion: done)
        }
    }

    func commandTempBasal(_ unitsPerHour: Double, duration: TimeInterval, timeout: TimeInterval = 5) -> PumpManagerError? {
        let outcome: PumpManagerError?? = completion(of: "enactTempBasal", timeout: timeout) { done in
            self.pumpManager.enactTempBasal(doseId: UUID(), unitsPerHour: unitsPerHour, for: duration, completion: done)
        }
        return outcome ?? nil
    }

    func steps(of packet: (any MedtrumBasePacketProtocol)?) -> Int? {
        guard let bytes = (packet as? SetTempBasalPacket)?.getRequestBytes() ?? (packet as? SetBolusPacket)?.getRequestBytes() else {
            return nil
        }
        return Int(bytes[1]) | Int(bytes[2]) << 8
    }

    func isStateNotSaved(_ error: PumpManagerError?, tempBasalCancelled: Bool = false) -> Bool {
        guard case let .deviceState(error)? = error, case let .stateNotSaved(cancelled)? = error as? MedtrumConnectError else {
            return false
        }
        return cancelled == tempBasalCancelled
    }

    func stallHost() -> () -> Void {
        let free = DispatchSemaphore(value: 0)
        let waitUntilFree = { _ = free.wait(timeout: .now() + 60) }
        pumpManager.pumpDelegate.notify { _ in waitUntilFree() }
        return { free.signal() }
    }

    func stallHost(for seconds: TimeInterval) {
        pumpManager.pumpDelegate.notify { _ in try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
    }

    /// Returns once the host took every call made so far, or holds a batch: nothing after that batch reaches it
    func waitForHost(of manager: MedtrumPumpManager? = nil, file: StaticString = #filePath, line: UInt = #line) {
        let taken = Locked(false)
        (manager ?? pumpManager)?.pumpDelegate.notify { _ in taken.value = true }
        let until = Date.now.addingTimeInterval(60)
        while !taken.value, delegate.heldBatchCount == 0 {
            guard Date.now < until else {
                return XCTFail("The host did not take the calls made to it", file: file, line: line)
            }
            // Alerts are issued on the main actor: the main thread has to run while it waits
            if Thread.isMainThread {
                RunLoop.main.run(until: Date.now.addingTimeInterval(0.002))
            } else {
                Thread.sleep(forTimeInterval: 0.002)
            }
        }
    }

    func stallHostAfterSaving(_ key: String) -> () -> Void {
        let free = DispatchSemaphore(value: 0)
        let stalled = Locked(false)
        delegate.afterSavingState = { saved in
            guard saved[key] != nil, !stalled.value else {
                return
            }
            stalled.value = true
            _ = free.wait(timeout: .now() + 60)
        }
        return { [delegate] in
            delegate?.afterSavingState = nil
            free.signal()
        }
    }

    func isUncertainDelivery(_ error: PumpManagerError?) -> Bool {
        if case .uncertainDelivery? = error {
            return true
        }
        return false
    }

    var uncertainDeliveryErrors: Int {
        delegate.errors.filter { error in
            if case .uncertainDelivery = error {
                return true
            }
            return false
        }.count
    }

    func finals(of dose: DoseEntry?) -> [DoseEntry] {
        guard let identity = dose?.syncIdentifier else {
            return []
        }
        return delegate.batches.flatMap(\.events).compactMap(\.dose)
            .filter { $0.syncIdentifier == identity && !$0.isMutable }
    }

    @discardableResult func assertOneFinal(
        of dose: DoseEntry?,
        _ message: @autoclosure () -> String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> DoseEntry? {
        let all = finals(of: dose)
        guard let first = all.first else {
            XCTFail("No final of \(dose.map { "\($0.type) \($0.startDate)" } ?? "-") \(message())", file: file, line: line)
            return nil
        }
        for other in all.dropFirst() where other != first {
            XCTFail("Two finals of \(first.type) \(first.startDate) differ: \(first) - \(other) \(message())", file: file, line: line)
        }
        return first
    }

    func reports(of type: DoseType) -> [DoseEntry] {
        delegate.batches.flatMap(\.events).compactMap(\.dose).filter { $0.type == type }
    }

    func completion<T>(of description: String, timeout: TimeInterval = 5, _ call: (@escaping (T) -> Void) -> Void) -> T? {
        let done = expectation(description: description)
        let result = Locked<T?>(nil)

        call { value in
            result.value = value
            done.fulfill()
        }

        wait(for: [done], timeout: timeout)
        return result.value
    }

    var uncertain: [(kind: UncertainDelivery.Kind, cause: UncertainDelivery.Cause, phase: UncertainDelivery.Phase, delivered: Double?, record: Int?)] {
        pumpManager.state.uncertainDeliveries.map { delivery in
            (delivery.kind, delivery.cause, pumpManager.state.phase(of: delivery), delivery.delivered, delivery.record)
        }
    }

    func settle() {
        pumpManager?.tempBasalEndQueue.sync {}

        for _ in 0 ..< 2 {
            let drained = expectation(description: "main queue drained")
            DispatchQueue.main.async {
                drained.fulfill()
            }
            wait(for: [drained], timeout: 5)

            waitForHost()
        }
    }
}
