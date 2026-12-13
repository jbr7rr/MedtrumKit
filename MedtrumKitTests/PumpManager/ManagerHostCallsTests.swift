import LoopKit
@testable import MedtrumKit
import XCTest

/// The calls to the host in the order they were made, and the host's dose ids - kept in the state, restored from a state
/// written by a driver without them
final class ManagerHostCallsTests: MedtrumManagerTestCase {
    private static let occlusion = MedtrumAlert.occlusionNotification.alert.identifier

    // MARK: Order

    /// An alert, retracted first and issued again, then its pump event, then the next batch with the state saved before
    /// it - in that order, the host slow to take each
    func testAlertItsPumpEventAndTheNextBatchReachTheHostInOrder() {
        makeManager(activePatchState(patchId: 236, scheduledRate: 0.7, sequence: 10, reservoir: 100))
        settle()
        let callsBefore = delegate.calls.count
        let batch = delegate.batches.count
        delegate.queue.async { Thread.sleep(forTimeInterval: 0.3) }

        pumpManager.emitAlert(alertType: .occlusionNotification, retractingFirst: true)
        pumpManager.emitPumpEvents([])
        settle()

        XCTAssertEqual(Array(delegate.calls.dropFirst(callsBefore)), [
            .alertRetracted(Self.occlusion),
            .alertIssued(Self.occlusion),
            .batch(batch),
            .stateSaved,
            .batch(batch + 1)
        ])
        XCTAssertEqual(delegate.batches[batch].events.first?.type, .alarm)
    }

    /// A batch the host takes only after a while holds up everything after it: an alert issued meanwhile reaches the host
    /// after that batch, not ahead of it
    func testAlertAfterAHeldBatchWaitsForIt() {
        makeManager(activePatchState(patchId: 236, scheduledRate: 0.7, sequence: 10, reservoir: 100))
        settle()
        let callsBefore = delegate.calls.count
        let batch = delegate.batches.count
        delegate.batchReply = .hold

        pumpManager.emitPumpEvents([])
        settle()
        pumpManager.emitAlert(alertType: .occlusionNotification)
        settle()
        XCTAssertEqual(Array(delegate.calls.dropFirst(callsBefore)), [.stateSaved, .batch(batch)], "nothing past the held batch")

        delegate.batchReply = .acknowledge
        delegate.releaseHeldBatches()
        settle()

        XCTAssertEqual(
            Array(delegate.calls.dropFirst(callsBefore)),
            [.stateSaved, .batch(batch), .alertIssued(Self.occlusion), .batch(batch + 1)]
        )
    }

    // MARK: Dose ids

    /// The temp basal set carries its command's dose id on every report; the one it replaced keeps its own, through the
    /// state it was saved in
    func testTempBasalCarriesItsCommandsDoseId() throws {
        let state = activePatchState(patchId: 251, scheduledRate: 0.7, sequence: 130, reservoir: 150)
        let ourStart = ManagerTempBasalScenarioTests.ourStart
        let ourEnd = ManagerTempBasalScenarioTests.ourEnd
        let old = runningTempBasal(rate: 1.2, startedAgo: 20 * Self.minute, duration: 30 * Self.minute, pumpStartTime: ourStart)
        let oldDoseId = try XCTUnwrap(old.doseId)
        state.basalDose = old
        state.basalState = .tempBasal
        alignPatchClock(state, patchTime: ourEnd)
        makeManager(state)

        link.script(
            CommandType.CANCEL_TEMP_BASAL,
            PatchBytes.segmentAnswer(command: CommandType.CANCEL_TEMP_BASAL, type: .STANDARD, rate: 0.7, sequence: 131, patchId: 251, start: ourEnd)
        )
        link.script(
            CommandType.SET_TEMP_BASAL,
            PatchBytes.segmentAnswer(
                command: CommandType.SET_TEMP_BASAL,
                type: .ABSOLUTE_TEMP,
                rate: 0.5,
                sequence: 132,
                patchId: 251,
                start: ourEnd.addingTimeInterval(1)
            )
        )
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.basalRecord(
                sequence: 131,
                patchId: 251,
                type: .ABSOLUTE_TEMP,
                start: ourStart,
                end: ourEnd,
                rate: 1.2,
                delivered: 0.35,
                endReason: .SUCCESS
            )
        )
        let doseId = UUID()
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute, doseId: doseId))
        settle()

        let new = reports(of: .tempBasal).filter { $0.unitsPerHour == 0.5 }
        XCTAssertFalse(new.isEmpty)
        XCTAssertTrue(new.allSatisfy { $0.doseId == doseId })
        let replaced = reports(of: .tempBasal).filter { $0.unitsPerHour == 1.2 }
        XCTAssertTrue(replaced.contains { !$0.isMutable }, "final")
        XCTAssertTrue(replaced.allSatisfy { $0.doseId == oldDoseId })
        XCTAssertEqual(pumpManager.state.basalDose.doseId, doseId)
    }

    /// A SetBolus and a SetTempBasal pending as the app was killed: the doses the next run takes over carry the dose ids
    /// saved with them
    func testPendingDosesTakenOverAfterARestartKeepTheirDoseIds() throws {
        let bolusDoseId = UUID()
        let tempBasalDoseId = UUID()
        let state = activePatchState(patchId: 236, scheduledRate: 0.7, sequence: 122, reservoir: 150)
        let sentAt = Date.now.addingTimeInterval(-20)
        state.pendingBolus = PendingBolus(units: 1, sentAt: sentAt, sequenceAtSend: 122, sequencePatchId: 236, automatic: true, doseId: bolusDoseId)
        state.pendingTempBasal = PendingTempBasal(
            unitsPerHour: 0.5,
            duration: 30 * Self.minute,
            automatic: true,
            sentAt: sentAt.addingTimeInterval(-60),
            sequenceAtSend: 122,
            priorSegmentStart: nil,
            cancelledAt: nil,
            doseId: tempBasalDoseId
        )
        // As the host saves it
        let data = try PropertyListSerialization.data(fromPropertyList: state.rawValue, format: .binary, options: 0)
        let saved = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        makeManager(MedtrumPumpState(rawValue: saved))

        XCTAssertNil(pumpManager.state.pendingBolus)
        XCTAssertEqual(pumpManager.state.bolusDose?.doseId, bolusDoseId)
        XCTAssertNil(pumpManager.state.pendingTempBasal)
        XCTAssertEqual(pumpManager.state.unconfirmedTempBasal?.doseId, tempBasalDoseId)
    }

    // MARK: State written without them

    /// A dose as the driver without dose ids saved it - every key but `doseId` - restores with none, and every other key
    /// as it was; one saved with `decisionId`, the earlier name, takes it as its dose id
    func testDoseSavedWithoutADoseIdRestoresWithNone() throws {
        let bolus = UnfinalizedDose(
            doseId: UUID(),
            units: 2,
            duration: 120,
            activationType: .automatic,
            insulinType: .novolog,
            confirmation: .uncertain,
            startDate: Date.now.addingTimeInterval(-300)
        )
        bolus.noteCommand(sentAt: bolus.startDate, uptime: nil, sequence: 41, patchId: 236)
        bolus.noteAnswer(recordSequence: 42, pumpStartTime: bolus.startDate.addingTimeInterval(2))
        let tempBasal = UnfinalizedDose(doseId: UUID(), tempRate: 1.2, duration: 1800, insulinType: nil, automatic: true)

        for dose in [bolus, tempBasal] {
            var raw = dose.rawValue
            XCTAssertNotNil(raw["doseId"])
            raw.removeValue(forKey: "doseId")
            let old = try plistRoundTrip(raw)

            let restored = try XCTUnwrap(UnfinalizedDose(rawValue: old))
            XCTAssertNil(restored.doseId)
            XCTAssertNil(restored.toDoseEntry(isMutable: true).doseId)
            XCTAssertTrue(NSDictionary(dictionary: restored.rawValue).isEqual(to: old), "every other key as it was")

            var earlier = old
            let decisionId = UUID()
            earlier["decisionId"] = decisionId.uuidString
            XCTAssertEqual(UnfinalizedDose(rawValue: try plistRoundTrip(earlier))?.doseId, decisionId)

            let kept = try XCTUnwrap(UnfinalizedDose(rawValue: try plistRoundTrip(dose.rawValue)))
            XCTAssertEqual(kept.doseId, dose.doseId)
            XCTAssertEqual(kept.toDoseEntry(isMutable: true).doseId, dose.doseId)
        }
    }

    /// Pending doses saved without a dose id restore with none
    func testPendingDosesSavedWithoutADoseIdRestoreWithNone() throws {
        let bolus = PendingBolus(units: 1, sentAt: Date.now, sequenceAtSend: 5, sequencePatchId: 236, automatic: true, doseId: UUID())
        var bolusRaw = bolus.rawValue
        bolusRaw.removeValue(forKey: "doseId")
        let oldBolus = try XCTUnwrap(PendingBolus(rawValue: try plistRoundTrip(bolusRaw)))
        XCTAssertNil(oldBolus.doseId)
        XCTAssertEqual(oldBolus.units, 1)
        XCTAssertEqual(oldBolus.sequencePatchId, 236)
        XCTAssertEqual(PendingBolus(rawValue: try plistRoundTrip(bolus.rawValue))?.doseId, bolus.doseId)

        let tempBasal = PendingTempBasal(
            unitsPerHour: 0.5,
            duration: 1800,
            automatic: false,
            sentAt: Date.now,
            sequenceAtSend: 5,
            priorSegmentStart: Date.now.addingTimeInterval(-600),
            cancelledAt: nil,
            doseId: UUID()
        )
        var tempBasalRaw = tempBasal.rawValue
        tempBasalRaw.removeValue(forKey: "doseId")
        let oldTempBasal = try XCTUnwrap(PendingTempBasal(rawValue: try plistRoundTrip(tempBasalRaw)))
        XCTAssertNil(oldTempBasal.doseId)
        XCTAssertEqual(oldTempBasal.unitsPerHour, 0.5)
        XCTAssertEqual(PendingTempBasal(rawValue: try plistRoundTrip(tempBasal.rawValue))?.doseId, tempBasal.doseId)
    }

    /// A pump state as the driver without dose ids saved it - with a running temp basal, a bolus and pending commands -
    /// restores to what the same state saved with them restores to, key for key, but for the dose ids
    func testPumpStateSavedWithoutDoseIdsRestoresKeyForKey() throws {
        let state = activePatchState(patchId: 236, scheduledRate: 0.7, sequence: 300, reservoir: 120)
        state.basalDose = runningTempBasal(rate: 1.2, startedAgo: 600, duration: 1800, pumpStartTime: Date.now.addingTimeInterval(-600))
        state.basalState = .tempBasal
        let bolus = UnfinalizedDose(
            doseId: UUID(),
            units: 1,
            duration: 60,
            activationType: .manualNoRecommendation,
            insulinType: nil,
            startDate: Date.now.addingTimeInterval(-30)
        )
        bolus.noteCommand(sentAt: bolus.startDate, uptime: nil, sequence: 300, patchId: 236)
        state.bolusDose = bolus
        state.pendingBolus = PendingBolus(units: 0.5, sentAt: Date.now, sequenceAtSend: 300, automatic: true, doseId: UUID())
        state.pendingTempBasal = PendingTempBasal(
            unitsPerHour: 0.3,
            duration: 1800,
            automatic: true,
            sentAt: Date.now,
            sequenceAtSend: 300,
            priorSegmentStart: nil,
            cancelledAt: nil,
            doseId: UUID()
        )

        let saved = try plistRoundTrip(state.rawValue)
        XCTAssertTrue(Self.containsDoseId(saved))
        let written = Self.withoutDoseIds(saved)
        XCTAssertFalse(Self.containsDoseId(written))

        let restored = MedtrumPumpState(rawValue: written)
        XCTAssertNil(restored.basalDose.doseId)
        XCTAssertNil(restored.bolusDose?.doseId)
        XCTAssertNil(restored.pendingBolus?.doseId)
        XCTAssertNil(restored.pendingTempBasal?.doseId)
        let restoredWithThem = MedtrumPumpState(rawValue: saved)
        XCTAssertEqual(restoredWithThem.bolusDose?.doseId, bolus.doseId)
        XCTAssertTrue(
            NSDictionary(dictionary: try plistRoundTrip(restored.rawValue))
                .isEqual(to: Self.withoutDoseIds(try plistRoundTrip(restoredWithThem.rawValue)))
        )
    }

    private func plistRoundTrip(_ raw: [String: Any]) throws -> [String: Any] {
        let data = try PropertyListSerialization.data(fromPropertyList: raw, format: .binary, options: 0)
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    private static func withoutDoseIds(_ raw: [String: Any]) -> [String: Any] {
        var raw = raw
        raw.removeValue(forKey: "doseId")
        for (key, value) in raw {
            if let nested = value as? [String: Any] {
                raw[key] = withoutDoseIds(nested)
            } else if let list = value as? [[String: Any]] {
                raw[key] = list.map(withoutDoseIds)
            }
        }
        return raw
    }

    private static func containsDoseId(_ raw: [String: Any]) -> Bool {
        raw["doseId"] != nil || raw.values.contains { value in
            if let nested = value as? [String: Any] {
                return containsDoseId(nested)
            }
            if let list = value as? [[String: Any]] {
                return list.contains(where: containsDoseId)
            }
            return false
        }
    }
}
