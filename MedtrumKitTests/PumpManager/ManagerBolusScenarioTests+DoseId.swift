import LoopKit
@testable import MedtrumKit
import XCTest

extension ManagerBolusScenarioTests {
    // MARK: - The host's dose id

    /// The tiny SMB of `testTinyBolusEndsOnItsCompletionAndIsFinalizedByItsRecordNumber`: the dose id of the command on
    /// its running report and on its final
    func testAnsweredBolusCarriesItsCommandsDoseIdToItsFinal() {
        let state = activePatchState(patchId: 236, scheduledRate: 0.7, sequence: 936, reservoir: 75.35)
        state.basalDose = runningTempBasal(rate: 1.25, startedAgo: 3, duration: 30 * Self.minute, pumpStartTime: Self.patchTime(397_084_662))
        state.basalState = .tempBasal
        alignPatchClock(state, patchTime: Self.patchTime(397_084_665))
        makeManager(state)
        let doseId = UUID()

        link.script(CommandType.SET_BOLUS, fragments: "0f1343000000a903ec00f907ab17b300")
        XCTAssertNil(commandBolus(0.05, activationType: .automatic, doseId: doseId))
        settle()

        XCTAssertEqual(pumpManager.state.bolusDose?.doseId, doseId)
        let started = delegate.batches.first?.events.first?.dose
        XCTAssertEqual(started?.isMutable, true)
        XCTAssertEqual(started?.doseId, doseId)

        link.notify("202a0080010006a803ec00f607ab17191000e205")
        settle()
        link.deliverFullStatus([
            "2f034401000020ee0d80010080000006a803ec2a",
            "2f03440200f607ab17193000e0052b33a817c5a8",
            "2f0344033b59a903ec00b5d602001905735c"
        ])
        settle()
        link.script(
            CommandType.GET_RECORD,
            fragments: "33634c010000aa2c01ff9e75aef7ec00a90301a0",
            "33634c02000000f907ab1701000100000000001e",
            "33634c03000000000000000000000000a3507873",
            "33634c040a3e52"
        )
        syncRecords()

        let final = assertOneFinal(of: started)
        XCTAssertEqual(final?.doseId, doseId)
        XCTAssertTrue(reports(of: .bolus).allSatisfy { $0.doseId == doseId }, "every report of it")
    }

    /// Killed while the SetBolus awaited its answer: the dose id is saved with the pending bolus, and the dose the next run
    /// takes over - reported running, then final from its record - carries it
    func testBolusAwaitingItsAnswerWhenTheAppWasKilledKeepsItsDoseIdAfterTheRestart() throws {
        makeManager(unansweredBolusState())
        let patchSentAt = pumpManager.state.pumpTime
        let doseId = UUID()
        let sent = try sendBolus(0.3, .timeout, doseId: doseId)
        XCTAssertTrue(isUncertainDelivery(sent.error))

        let pending = try XCTUnwrap((sent.atWrite["pendingBolus"] as? PendingBolus.RawValue).flatMap(PendingBolus.init(rawValue:)))
        XCTAssertEqual(pending.doseId, doseId)

        try restart(from: sent.atWrite)
        XCTAssertEqual(pumpManager.state.bolusDose?.doseId, doseId)

        pumpManager.ensureCurrentPumpData(completion: nil)
        settle()
        let started = delegate.batches.first?.events.first?.dose
        XCTAssertEqual(started?.type, .bolus)
        XCTAssertEqual(started?.doseId, doseId)

        advanceClock(by: 173)
        link.deliverFullStatus([
            "2f030301000020ee0d800200800000063703f7ab",
            "2f03030200ca31cc172f20009d092493c917d076",
            "2f030303ab563703f7005ea202009a0827bb"
        ])
        settle()
        link.notify("20000138" + "03f700")
        settle()
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 824, patchId: 247, start: patchSentAt.addingTimeInterval(2), amount: 0.3, delivered: 0.3)
        )
        syncRecords()

        let final = assertOneFinal(of: started)
        XCTAssertEqual(final?.doseId, doseId)
    }
}
