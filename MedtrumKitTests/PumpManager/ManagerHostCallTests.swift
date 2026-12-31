import LoopKit
@testable import MedtrumKit
import XCTest

final class ManagerHostCallTests: MedtrumManagerTestCase {
    func testDoseSavedWithADecisionIdKeepsItAsItsDoseId() throws {
        let id = UUID()
        var raw = UnfinalizedDose(units: 1, duration: 60, activationType: .automatic, insulinType: nil).rawValue
        raw["decisionId"] = id.uuidString

        let dose = try XCTUnwrap(UnfinalizedDose(rawValue: raw))
        XCTAssertEqual(dose.doseId, id)
        XCTAssertEqual(dose.rawValue["doseId"] as? String, id.uuidString)
    }

    func testNextCallWaitsForTheBatchTheHostIsStoring() {
        makeManager(activePatchState(patchId: 236, scheduledRate: 0.6, sequence: 122, reservoir: 168.6))
        delegate.batchReply = .hold
        pumpManager.emitPumpEvents([NewPumpEvent.replacedPump()])
        pumpManager.emitReservoirLevel()
        settle()
        XCTAssertEqual(delegate.batches.count, 1)
        XCTAssertEqual(delegate.reservoirReads.count, 0, "sent while the batch was being stored")

        delegate.releaseHeldBatches()
        settle()
        XCTAssertEqual(delegate.reservoirReads.count, 1)
    }

    func testStatusHasTheReservoirLevelOfAPatchOnly() {
        makeManager(activePatchState(patchId: 236, scheduledRate: 0.6, sequence: 122, reservoir: 168.6))
        XCTAssertEqual(pumpManager.status.reservoirLevel, .measured(units: 168.6))

        pumpManager.state.pumpState = .reservoirEmpty
        XCTAssertEqual(pumpManager.status.reservoirLevel, .measured(units: 0))

        pumpManager.state.patchId = Data()
        XCTAssertNil(pumpManager.status.reservoirLevel)
    }
}

extension ManagerBolusScenarioTests {
    // MARK: - Dose ids

    func testBolusIsReportedWithItsDoseId() {
        makeManager(activePatchState(patchId: 236, scheduledRate: 0.6, sequence: 122, reservoir: 168.6))
        link.script(CommandType.SET_BOLUS, fragments: "0f13280000007b00ec009786a8178900")
        let id = UUID()
        let error: PumpManagerError?? = completion(of: "enactBolus") { done in
            self.pumpManager.enactBolus(doseId: id, units: 2, activationType: .automatic, completion: done)
        }
        settle()

        XCTAssertNil(error ?? nil)
        XCTAssertEqual(reports(of: .bolus).map(\.doseId), [id])
    }

    func testBolusTakenOverAfterAKillKeepsItsDoseId() throws {
        makeManager(unansweredBolusState())
        let sent = try sendBolus(0.3, .timeout)
        let id = try XCTUnwrap(pumpManager.state.bolusDose?.doseId)

        try restart(from: sent.atWrite)
        XCTAssertEqual(pumpManager.state.bolusDose?.doseId, id)
    }
}

extension ManagerTempBasalScenarioTests {
    // MARK: - Dose ids

    func testTempBasalIsReportedWithItsDoseId() {
        makeManager(activePatchState(patchId: 251, scheduledRate: 0.7, sequence: 131, reservoir: 150))
        link.script(CommandType.SET_TEMP_BASAL, setAnswer())
        let id = UUID()
        let error: PumpManagerError?? = completion(of: "enactTempBasal") { done in
            self.pumpManager.enactTempBasal(doseId: id, unitsPerHour: 0.5, for: 30 * Self.minute, completion: done)
        }
        settle()

        XCTAssertNil(error ?? nil)
        XCTAssertEqual(reports(of: .tempBasal).map(\.doseId), [id])
    }

    func testTempBasalTakenOverAfterAKillKeepsItsDoseId() {
        let id = UUID()
        let state = activePatchState(patchId: 251, scheduledRate: 0.7, sequence: 119, reservoir: 150)
        state.pendingTempBasal = PendingTempBasal(
            doseId: id,
            unitsPerHour: 1,
            duration: Self.hour,
            automatic: true,
            sentAt: Date.now,
            sequenceAtSend: 119,
            priorSegmentStart: nil,
            cancelledAt: nil
        )
        makeManager(MedtrumPumpState(rawValue: state.rawValue))

        XCTAssertEqual(pumpManager.state.unconfirmedTempBasal?.doseId, id)
    }

    func testUnansweredTempBasalShownByAStatusKeepsItsDoseId() throws {
        startUnansweredTempBasal()
        let id = try XCTUnwrap(pumpManager.state.unconfirmedTempBasal?.doseId)

        link.notify(PatchBytes.basalNotification(type: .ABSOLUTE_TEMP, sequence: 119, patchId: 251, start: Self.patchTime(399_933_336), rate: 0))
        settle()

        XCTAssertNil(pumpManager.state.unconfirmedTempBasal)
        XCTAssertEqual(reports(of: .tempBasal).last?.doseId, id)
    }

    func testUnansweredTempBasalFoundByItsRecordKeepsItsDoseId() throws {
        startUnansweredTempBasal()
        let id = try XCTUnwrap(pumpManager.state.unconfirmedTempBasal?.doseId)

        advanceClock(by: 302)
        link.notify("200001" + "7800fb00")
        link.script(CommandType.GET_RECORD, PatchBytes.basalRecord(
            sequence: 120, patchId: 251, type: .ABSOLUTE_TEMP, start: Self.patchTime(399_933_336), end: Self.c1, rate: 0, delivered: 0
        ))
        syncRecords()

        XCTAssertNil(pumpManager.state.unconfirmedTempBasal)
        let final = try XCTUnwrap(reports(of: .tempBasal).last { !$0.isMutable })
        XCTAssertEqual(final.unitsPerHour, 0)
        XCTAssertEqual(final.doseId, id)
    }
}
