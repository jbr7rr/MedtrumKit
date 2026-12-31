import LoopKit
@testable import MedtrumKit
import XCTest

extension ManagerBolusScenarioTests {
    func sendBolusCancelledAsItIsOut(
        _ answer: FakeMedtrumLink.Answer,
        cancelWritten: Bool
    ) -> (error: PumpManagerError??, cancel: PumpManagerResult<DoseEntry?>?) {
        makeManager(activePatchState(patchId: 236, scheduledRate: 0.6, sequence: 122, reservoir: 168.6))
        pumpManager.dosingHandOverTimeout = 1
        let releaseHost = stallHostAfterSaving("pendingBolus")
        defer { releaseHost() }
        link.script(CommandType.SET_BOLUS, answer)
        if cancelWritten {
            link.script(CommandType.CANCEL_BOLUS, fragments: "0714040000004800")
        }

        let sent = expectation(description: "enactBolus")
        let error = Locked<PumpManagerError??>(nil)
        pumpManager.enactBolus(doseId: UUID(), units: 2, activationType: .manualNoRecommendation) { outcome in
            error.value = outcome
            sent.fulfill()
        }
        let until = Date.now.addingTimeInterval(5)
        while pumpManager.state.pendingBolus == nil, Date.now < until {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertNotNil(pumpManager.state.pendingBolus, "out")
        let cancel = startCancel()
        XCTAssertEqual(pumpManager.state.bolusState, .canceling, "of the bolus out")

        wait(for: [sent], timeout: 10)
        let cancelled = cancel()
        releaseHost()
        settle()
        return (error.value, cancelled)
    }

    func startAnsweredBolus() {
        makeManager(activePatchState(patchId: 236, scheduledRate: 0.6, sequence: 122, reservoir: 168.6))
        link.script(CommandType.SET_BOLUS, fragments: "0f13280000007b00ec009786a8178900")
        XCTAssertNil(commandBolus(2.0))
        XCTAssertEqual(pumpManager.state.bolusState, .inProgress)
    }

    func holdCommandLock() -> () -> Void {
        let held = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { [pumpManager] in
            pumpManager?.withCommandLock {
                held.signal()
                _ = release.wait(timeout: .now() + 30)
            }
        }
        held.wait()
        return { release.signal() }
    }

    func startCancel() -> () -> PumpManagerResult<DoseEntry?>? {
        let done = expectation(description: "cancelBolus")
        let result = Locked<PumpManagerResult<DoseEntry?>?>(nil)
        pumpManager.cancelBolus { outcome in
            result.value = outcome
            done.fulfill()
        }
        return { [unowned self] in
            wait(for: [done], timeout: 5)
            return result.value
        }
    }

    func completeAnsweredBolus() -> DoseEntry? {
        makeManager(activePatchState(patchId: 236, scheduledRate: 0.6, sequence: 122, reservoir: 168.6))
        link.script(CommandType.SET_BOLUS, fragments: "0f13280000007b00ec009786a8178900")
        XCTAssertNil(commandBolus(2.0))
        link.notify("202211802800040d7b00ec000000000000")
        settle()

        XCTAssertEqual(pumpManager.state.awaitingRecord.first?.recordSequence, 123)
        return delegate.batches.first?.events.first?.dose
    }

    func cancelledThenUnansweredBolus(patchSentAt: Date) throws -> (cancelled: DoseEntry, unanswered: DoseEntry) {
        let state = activePatchState(patchId: 236, scheduledRate: 0.6, sequence: 122, reservoir: 168.6)
        alignPatchClock(state, patchTime: patchSentAt)
        makeManager(state)

        link.script(CommandType.SET_BOLUS, fragments: "0f13280000007b00ec009786a8178900")
        XCTAssertNil(commandBolus(2.0))
        link.notify("202210000800280d0000000000")
        link.script(CommandType.CANCEL_BOLUS, fragments: "0714040000004800")
        guard case .success? = commandCancelBolus() else {
            XCTFail("Cancel failed")
            throw CancellationError()
        }
        settle()

        let cancelled = try XCTUnwrap(delegate.batches.first?.events.first?.dose)
        XCTAssertEqual(pumpManager.state.awaitingRecord.first?.deliveredUnits ?? 0, 0.4, accuracy: 0.001)
        XCTAssertEqual(pumpManager.state.currentSequenceNumber, 122)

        Thread.sleep(forTimeInterval: 1.05)

        link.script(CommandType.SET_BOLUS, .timeout)
        XCTAssertTrue(isUncertainDelivery(commandBolus(2.0)))
        settle()
        let unanswered = try XCTUnwrap(reports(of: .bolus).first { $0.syncIdentifier != cancelled.syncIdentifier })
        XCTAssertEqual(pumpManager.state.bolusDose?.snapshot.sequenceAtSend, 123)

        advanceClock(by: 3 * Self.minute)
        link.notify("200200802800")
        link.notify("200001" + "7c00ec00")
        settle()
        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertEqual(pumpManager.state.currentSequenceNumber, 124)
        XCTAssertEqual(pumpManager.state.awaitingRecord.count, 2)

        return (cancelled, unanswered)
    }

    func takeOverUnansweredBolusAndEndItAtItsDeadline(
        confirmingRecords: Bool = true,
        answer: FakeMedtrumLink.Answer = .timeout
    ) throws -> DoseEntry? {
        makeManager(unansweredBolusState())
        try restart(from: try sendBolus(0.3, answer).atWrite)
        pumpManager.ensureCurrentPumpData(completion: nil)
        settle()
        let started = delegate.batches.first?.events.first?.dose
        XCTAssertNil(started?.deliveredUnits, "counted in full")

        advanceClock(by: 173)
        if confirmingRecords {
            link.deliverFullStatus([
                "2f030301000020ee0d800200800000063703f7ab",
                "2f03030200ca31cc172f20009d092493c917d076",
                "2f030303ab563703f7005ea202009a0827bb"
            ])
        } else {
            link.deliverFullStatus(notification: "200000", duringReconnect: false)
        }
        settle()
        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertNil(delegate.batches.last?.events.last?.dose?.deliveredUnits, "counted in full until its record")
        return started
    }

    func endUnansweredBolusAtItsDeadline() {
        advanceClock(by: 173)
        link.deliverFullStatus([
            "2f030301000020ee0d800200800000063703f7ab",
            "2f03030200ca31cc172f20009d092493c917d076",
            "2f030303ab563703f7005ea202009a0827bb"
        ])
        settle()
        XCTAssertNil(pumpManager.state.bolusDose)
    }

    private static let unansweredBolusTempBasalEnd = Date.fromMedtrumSeconds(0x17CC_31CA + 200)

    func unansweredBolusTempBasalRecord(sequence: Int) -> [String] {
        PatchBytes.basalRecord(
            sequence: sequence,
            patchId: 247,
            type: .ABSOLUTE_TEMP,
            start: Date.fromMedtrumSeconds(0x17CC_31CA),
            end: Self.unansweredBolusTempBasalEnd,
            rate: 2.35,
            delivered: 0.15
        )
    }

    func cancelTempBasalReadingItsRecords(cancelRecord: Int, _ records: [[String]]) {
        link.script(CommandType.CANCEL_TEMP_BASAL, PatchBytes.segmentAnswer(
            command: CommandType.CANCEL_TEMP_BASAL,
            type: .STANDARD,
            rate: 0.6,
            sequence: cancelRecord,
            patchId: 247,
            start: Self.unansweredBolusTempBasalEnd
        ))
        for record in records {
            link.script(CommandType.GET_RECORD, record)
        }
        XCTAssertNil(commandTempBasal(0, duration: 0))
        settle()
        XCTAssertEqual(link.writtenCommands.filter { $0 == CommandType.GET_RECORD }.count, records.count, "read as it ended")
    }

    func unansweredBolusState() -> MedtrumPumpState {
        let state = activePatchState(patchId: 247, scheduledRate: 0.6, sequence: 823, reservoir: 123.15)
        state.basalDose = runningTempBasal(
            rate: 2.35,
            startedAgo: 1,
            duration: 30 * Self.minute,
            pumpStartTime: Date.fromMedtrumSeconds(0x17CC_31CA)
        )
        state.basalState = .tempBasal
        alignPatchClock(state, patchTime: Date.fromMedtrumSeconds(0x17CC_31CB))
        return state
    }

    func startUnansweredBolus() {
        makeManager(unansweredBolusState())

        link.script(CommandType.SET_BOLUS, .timeout)

        XCTAssertTrue(isUncertainDelivery(commandBolus(0.3)))
        settle()

        XCTAssertEqual(link.writes.first?.encoded(sequence: 0x06), "09130600010600000500")
        XCTAssertEqual(pumpManager.state.bolusState, .inProgress)
        XCTAssertEqual(pumpManager.state.bolusDose?.confirmation, .uncertain)

        XCTAssertEqual(delegate.batches.count, 1)
        let started = delegate.batches.first?.events.first?.dose
        XCTAssertEqual(started?.isMutable, true)
        XCTAssertNil(started?.deliveredUnits)
        XCTAssertEqual(uncertainDeliveryErrors, 1)
        XCTAssertEqual(delegate.errors.count, 1)
        XCTAssertTrue(pumpManager.status.deliveryIsUncertain)
        XCTAssertEqual(delegate.statusUpdates.last?.status.deliveryIsUncertain, true)
    }
}
