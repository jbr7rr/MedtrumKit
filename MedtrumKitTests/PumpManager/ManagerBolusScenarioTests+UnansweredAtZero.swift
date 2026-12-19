@testable import MedtrumKit
import XCTest

extension ManagerBolusScenarioTests {
    // MARK: - An unanswered bolus at 0 U: what keeps it in full

    func testUnansweredBolusIsCountedInFullWithARecordSkippedBeforeOneReadInPlace() {
        startUnansweredBolus()
        let started = delegate.batches.first?.events.first?.dose
        endUnansweredBolusAtItsDeadline()

        link.notify("200001" + "3903f700")
        settle()
        let garbled = FakeMedtrumLink.Answer.garbled(PatchBytes.otherRecord(type: 3, sequence: 824, patchId: 247))
        link.script(CommandType.GET_RECORD, garbled)
        link.script(CommandType.GET_RECORD, garbled)
        link.script(CommandType.GET_RECORD, PatchBytes.otherRecord(type: 3, sequence: 825, patchId: 247))
        syncRecords()
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 825)

        advanceClock(by: 15 * Self.minute)
        syncRecords()

        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 0.3, accuracy: 0.001)
        XCTAssertEqual(delegate.alerts.count, 1)
    }

    func testUnansweredBolusIsCountedInFullWithAnotherPatchsRecordInPlace() {
        startUnansweredBolus()
        let started = delegate.batches.first?.events.first?.dose
        endUnansweredBolusAtItsDeadline()

        link.notify("200001" + "3803f700")
        settle()
        link.script(CommandType.GET_RECORD, PatchBytes.otherRecord(type: 3, sequence: 824, patchId: 0x1234))
        syncRecords()

        advanceClock(by: 15 * Self.minute)
        syncRecords()

        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 0.3, accuracy: 0.001)
        XCTAssertEqual(delegate.alerts.count, 1)
    }

    func testUnansweredBolusThePatchNeverRanIsFinalizedAtZeroAsTheSessionEnds() {
        startUnansweredBolus()
        let started = delegate.batches.first?.events.first?.dose
        endUnansweredBolusAtItsDeadline()
        XCTAssertEqual(finals(of: started).count, 0)

        pumpManager.forceDeactivatePatch()
        settle()

        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(delegate.alerts.count, 0)
    }

    func testUnansweredBolusIsCountedInFullAsTheSessionEndsBeforeItsDeadlineByTheWallClock() {
        startUnansweredBolus()
        let started = delegate.batches.first?.events.first?.dose
        endUnansweredBolusAtItsDeadline()

        changeWallClock(by: -Self.hour)
        pumpManager.forceDeactivatePatch()
        settle()

        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 0.3, accuracy: 0.001)
        XCTAssertEqual(delegate.alerts.count, 1)
    }

    func testUnansweredBolusIsCountedInFullWithTheRecordNumberToldOnlyBeforeTheClockWentBack() {
        makeManager(unansweredBolusState())
        changeWallClock(by: Self.hour)
        confirmRecordSequence()
        changeWallClock(by: -Self.hour)

        link.script(CommandType.SET_BOLUS, .timeout)
        XCTAssertTrue(isUncertainDelivery(commandBolus(0.3)))
        settle()
        let started = delegate.batches.first?.events.first?.dose

        advanceClock(by: 173)
        link.deliverFullStatus(notification: "200000", duringReconnect: false)
        settle()
        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertGreaterThan(pumpManager.state.sequenceConfirmedAt ?? .distantPast, pumpManager.now(), "told later, by the wall clock")

        advanceClock(by: 61 * Self.minute)
        syncRecords()

        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 0.3, accuracy: 0.001)
        XCTAssertEqual(delegate.alerts.count, 1)
    }

    func testBolusAwaitingItsAnswerWhenTheAppWasKilledIsCountedInFullWithTheRecordNumberToldOnlyInTheRunBefore() throws {
        makeManager(unansweredBolusState())
        changeWallClock(by: Self.hour)
        confirmRecordSequence()
        changeWallClock(by: -Self.hour)

        try restart(from: try sendBolus(0.3, .timeout).atWrite)
        pumpManager.ensureCurrentPumpData(completion: nil)
        settle()
        let started = delegate.batches.first?.events.first?.dose
        XCTAssertNotNil(pumpManager.state.sequenceConfirmedAt, "saved")

        advanceClock(by: 173)
        link.deliverFullStatus(notification: "200000", duringReconnect: false)
        settle()
        XCTAssertNil(pumpManager.state.bolusDose)

        advanceClock(by: 15 * Self.minute)
        syncRecords()

        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 0.3, accuracy: 0.001)
        XCTAssertEqual(delegate.alerts.count, 1)
    }

    func testUnansweredBolusIsCountedInFullWithTheRecordNumberToldOnlyBeforeItsDeadline() {
        startUnansweredBolus()
        let started = delegate.batches.first?.events.first?.dose

        advanceClock(by: 60)
        confirmRecordSequence()
        advanceClock(by: 113)
        link.deliverFullStatus(notification: "200000", duringReconnect: false)
        settle()
        XCTAssertNil(pumpManager.state.bolusDose)

        advanceClock(by: 61 * Self.minute)
        syncRecords()

        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 0.3, accuracy: 0.001)
        XCTAssertEqual(delegate.alerts.count, 1)
    }

    func testUnansweredBolusIsCountedInFullAsTheWallClockJumpsForwardRightAfterItWentOut() {
        startUnansweredBolus()
        let started = delegate.batches.first?.events.first?.dose

        changeWallClock(by: Self.hour)
        uptimeOffset.mutate { $0 += 10 }
        link.deliverFullStatus([
            "2f030301000020ee0d800200800000063703f7ab",
            "2f03030200ca31cc172f20009d092493c917d076",
            "2f030303ab563703f7005ea202009a0827bb"
        ])
        settle()
        XCTAssertNil(pumpManager.state.bolusDose, "past its deadline by the wall clock")

        changeWallClock(by: 1 * Self.minute)
        uptimeOffset.mutate { $0 += 10 }
        confirmRecordSequence()
        changeWallClock(by: 16 * Self.minute)
        uptimeOffset.mutate { $0 += 10 }
        syncRecords()

        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 0.3, accuracy: 0.001)
        XCTAssertEqual(delegate.alerts.count, 1)
    }

    func testUnansweredBolusThePatchNeverRanIsFinalizedAtZeroAcrossPhoneSleep() {
        startUnansweredBolus()
        let started = delegate.batches.first?.events.first?.dose

        advanceClock(by: 173)
        link.deliverFullStatus([
            "2f030301000020ee0d800200800000063703f7ab",
            "2f03030200ca31cc172f20009d092493c917d076",
            "2f030303ab563703f7005ea202009a0827bb"
        ])
        settle()
        XCTAssertNil(pumpManager.state.bolusDose)

        for _ in 0 ..< 3 {
            advanceClock(by: 5 * Self.minute)
            confirmRecordSequence()
        }
        advanceClock(by: 1 * Self.minute)
        syncRecords()

        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(delegate.alerts.count, 0)
    }

    func testUnansweredBolusCountsTheRecordsReadAsATempBasalEnds() {
        startUnansweredBolus()
        let started = delegate.batches.first?.events.first?.dose
        endUnansweredBolusAtItsDeadline()

        cancelTempBasalReadingItsRecords(cancelRecord: 824, [unansweredBolusTempBasalRecord(sequence: 824)])
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 824)
        XCTAssertEqual(finals(of: started).count, 0, "not 15 min yet")

        advanceClock(by: 15 * Self.minute)
        syncRecords()

        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(delegate.alerts.count, 0)
    }

    func testUnansweredBolusIsFinalizedByItsRecordReadAsATempBasalEnds() {
        startUnansweredBolus()
        let started = delegate.batches.first?.events.first?.dose
        let patchSentAt = pumpManager.state.pumpTime
        endUnansweredBolusAtItsDeadline()

        cancelTempBasalReadingItsRecords(cancelRecord: 825, [
            PatchBytes.bolusRecord(sequence: 824, patchId: 247, start: patchSentAt.addingTimeInterval(2), amount: 0.3, delivered: 0.3),
            unansweredBolusTempBasalRecord(sequence: 825)
        ])
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 825)
        XCTAssertEqual(pumpManager.recordStore.records.first { $0.id == 824 }?.outcome?.hasPrefix("finalized bolus"), true)

        advanceClock(by: 15 * Self.minute)
        syncRecords()

        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 0.3, accuracy: 0.001)
        XCTAssertEqual(delegate.alerts.count, 0)
    }
}
