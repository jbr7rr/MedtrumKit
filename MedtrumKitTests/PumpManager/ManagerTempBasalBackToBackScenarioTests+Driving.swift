import LoopKit
@testable import MedtrumKit
import XCTest

extension ManagerTempBasalBackToBackScenarioTests {
    // MARK: - Driving

    @discardableResult func runFirst(
        patchId: UInt64 = ManagerTempBasalBackToBackScenarioTests.patchId,
        sequence: Int = 130,
        rate: Double = 1.2,
        patchAhead: TimeInterval = 0
    ) -> UnfinalizedDose {
        let state = activePatchState(patchId: patchId, scheduledRate: 0.7, sequence: sequence, reservoir: 150)
        let tempBasal = runningTempBasal(rate: rate, startedAgo: 20 * Self.minute, duration: 30 * Self.minute, pumpStartTime: Self.start1)
        state.basalDose = tempBasal
        state.basalState = .tempBasal
        state.lastSegmentStart = Self.start1
        alignPatchClock(state, patchTime: Self.end1.addingTimeInterval(patchAhead))
        makeManager(state)
        return tempBasal
    }

    func scriptReplacement(of n: Int, patchId: UInt64 = ManagerTempBasalBackToBackScenarioTests.patchId, rate: Double? = nil) {
        let (end, record, defaultRate) = n == 1 ? (Self.end1, 131, 0.5) : (Self.end2, 133, 0.8)
        let rate = rate ?? defaultRate
        link.script(CommandType.CANCEL_TEMP_BASAL, cancelAnswer(record: record, at: end, patchId: patchId))
        link.script(CommandType.SET_TEMP_BASAL, setAnswer(rate: rate, record: record + 1, at: end.addingTimeInterval(1), patchId: patchId))
    }

    func cancelAnswer(record: Int, at end: Date, patchId: UInt64 = ManagerTempBasalBackToBackScenarioTests.patchId) -> [String] {
        PatchBytes.segmentAnswer(command: CommandType.CANCEL_TEMP_BASAL, type: .STANDARD, rate: 0.7, sequence: record, patchId: patchId, start: end)
    }

    func setAnswer(rate: Double, record: Int, at start: Date, patchId: UInt64 = ManagerTempBasalBackToBackScenarioTests.patchId) -> [String] {
        PatchBytes.segmentAnswer(command: CommandType.SET_TEMP_BASAL, type: .ABSOLUTE_TEMP, rate: rate, sequence: record, patchId: patchId, start: start)
    }

    func recordOfFirst(
        delivered: Double,
        patchId: UInt64 = ManagerTempBasalBackToBackScenarioTests.patchId,
        end: Date = ManagerTempBasalBackToBackScenarioTests.end1
    ) -> [String] {
        PatchBytes.basalRecord(
            sequence: 131, patchId: patchId, type: .ABSOLUTE_TEMP, start: Self.start1, end: end, rate: 1.2, delivered: delivered
        )
    }

    func recordOfSecond(
        delivered: Double,
        end: Date = ManagerTempBasalBackToBackScenarioTests.end2,
        rate: Double = 0.5,
        endReason: BasalEndReason = .SUCCESS
    ) -> [String] {
        PatchBytes.basalRecord(
            sequence: 133,
            patchId: Self.patchId,
            type: .ABSOLUTE_TEMP,
            start: Self.end1.addingTimeInterval(1),
            end: end,
            rate: rate,
            delivered: delivered,
            endReason: endReason
        )
    }

    func scheduledSecond(sequence: Int, at: Date) -> [String] {
        PatchBytes.basalRecord(
            sequence: sequence, patchId: Self.patchId, type: .STANDARD, start: at, end: at.addingTimeInterval(1), rate: 0.7, delivered: 0
        )
    }

    func recordsThroughTheSecond(
        delivered: Double,
        rate: Double = 0.5,
        endReason: BasalEndReason = .SUCCESS,
        end: Date = ManagerTempBasalBackToBackScenarioTests.end2
    ) -> [FakeMedtrumLink.Answer] {
        [
            .fragments(recordOfFirst(delivered: 0.35)),
            .fragments(scheduledSecond(sequence: 132, at: Self.end1)),
            .fragments(recordOfSecond(delivered: delivered, end: end, rate: rate, endReason: endReason))
        ]
    }

    func bolusAnswer(record: Int, start: Date) -> [String] {
        let body = UInt64(record).toData(length: 2) + Self.patchId.toData(length: 2) + start.toMedtrumSeconds()
        return PatchBytes.answer(command: CommandType.SET_BOLUS, body: body)
    }

    func completion(delivered: Double, record: Int) -> String {
        let storage = UInt64(record).toData(length: 2) + Self.patchId.toData(length: 2)
        return "200211" + "80" + UInt64((delivered / 0.05).rounded()).toData(length: 2).hexEncodedString() +
            storage.hexEncodedString() + "0000000000"
    }

    func heartbeat() {
        confirmRecordSequence()
        if pumpManager.heartbeatSync() == .records {
            syncRecords(.awaitingDoses)
        }
    }

    func running(rate: Double, from start: Date, sequence: Int) -> String {
        PatchBytes.basalNotification(type: .ABSOLUTE_TEMP, sequence: sequence, patchId: Self.patchId, start: start, rate: rate)
    }

    func halt(_ state: PatchState, at: Date?, newestRecord: Int) -> String {
        let storage = UInt64(newestRecord).toData(length: 2) + Self.patchId.toData(length: 2)
        guard let at else {
            return (Data([state.rawValue, 0x00, 0x01]) + storage).hexEncodedString()
        }
        return (Data([state.rawValue, 0x01, 0x01]) + at.toMedtrumSeconds() + storage).hexEncodedString()
    }

    func batchIndex(ofFinal final: DoseEntry) -> Int? {
        delegate.batches.firstIndex { batch in
            batch.events.contains { $0.dose?.syncIdentifier == final.syncIdentifier && $0.dose?.isMutable == false }
        }
    }
}
