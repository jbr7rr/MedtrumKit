import LoopKit
@testable import MedtrumKit
import XCTest

extension ManagerBolusScenarioTests {
    // MARK: - Commands queued on the command lock

    func testBolusQueuedBehindAnotherIsRefusedWithoutGoingOut() {
        makeManager(activePatchState(patchId: 236, scheduledRate: 0.7, sequence: 936, reservoir: 75))

        let secondDone = expectation(description: "second bolus")
        let secondResult = Locked<PumpManagerError?>(nil)
        link.script(CommandType.SET_BOLUS, .fragments(["0f1343000000a903ec00f907ab17b300"])) { [unowned self] in
            pumpManager.enactBolus(doseId: UUID(), units: 1, activationType: .manualNoRecommendation) { error in
                secondResult.value = error
                secondDone.fulfill()
            }
            Thread.sleep(forTimeInterval: 0.3)
        }

        XCTAssertNil(commandBolus(0.05, activationType: .automatic))
        wait(for: [secondDone], timeout: 5)
        settle()

        XCTAssertEqual(link.writtenCommands, [CommandType.SET_BOLUS])
        guard case let .deviceState(error)? = secondResult.value, case .isBolussing? = error as? MedtrumConnectError else {
            XCTFail("The second bolus was not refused as bolusing: \(String(describing: secondResult.value))")
            return
        }
        XCTAssertEqual(pumpManager.state.bolusDose?.value, 0.05)
        XCTAssertEqual(pumpManager.state.bolusState, .inProgress)
        XCTAssertEqual(reports(of: .bolus).count, 1)
    }

    func testRejectedBolusLeavesWhatOtherOperationsHaveInTheState() {
        makeManager(activePatchState(patchId: 236, scheduledRate: 0.7, sequence: 936, reservoir: 75))

        let running = UnfinalizedDose(units: 0.5, duration: 20, activationType: .manualNoRecommendation, insulinType: nil)
        let cancelDone = expectation(description: "cancelBolus")
        link.script(CommandType.SET_BOLUS, .failure(.invalidResponse(code: 8))) { [unowned self] in
            pumpManager.state.bolusDose = running
            pumpManager.cancelBolus { _ in cancelDone.fulfill() }
        }
        link.script(CommandType.CANCEL_BOLUS, fragments: "0714040000004800")

        let atRejection = Locked<(bolus: UnfinalizedDose?, cancelingSince: Date?)?>(nil)
        let rejected: PumpManagerError?? = completion(of: "enactBolus") { done in
            self.pumpManager.enactBolus(doseId: UUID(), units: 1, activationType: .manualNoRecommendation) { error in
                atRejection.value = (self.pumpManager.state.bolusDose, self.pumpManager.state.cancelingBolusSince)
                done(error)
            }
        }
        wait(for: [cancelDone], timeout: 5)
        settle()

        XCTAssertNotNil(rejected ?? nil, "turned down")
        XCTAssertEqual(link.writtenCommands, [CommandType.SET_BOLUS, CommandType.CANCEL_BOLUS])
        XCTAssertTrue(atRejection.value?.bolus === running, "the running bolus was taken out of the state")
        XCTAssertNotNil(atRejection.value?.cancelingSince, "the cancel waiting to go out was cleared")
    }

    func testBolusWhoseConnectFailsIsReportedAtOnceAndLeavesTheRunningOne() {
        makeManager(activePatchState(patchId: 236, scheduledRate: 0.7, sequence: 936, reservoir: 75))

        let secondResult = Locked<PumpManagerError?>(nil)
        let secondReportedDuringTheFirst = Locked(false)
        let secondDone = expectation(description: "second bolus")
        link.script(CommandType.SET_BOLUS, .fragments(["0f1343000000a903ec00f907ab17b300"])) { [unowned self] in
            link.connectError = .failedToConnectToDevice
            let reported = DispatchSemaphore(value: 0)
            pumpManager.enactBolus(doseId: UUID(), units: 1, activationType: .manualNoRecommendation) { error in
                secondResult.value = error
                reported.signal()
                secondDone.fulfill()
            }
            secondReportedDuringTheFirst.value = reported.wait(timeout: .now() + 1) == .success
            link.connectError = nil
        }

        XCTAssertNil(commandBolus(0.05, activationType: .automatic))
        wait(for: [secondDone], timeout: 5)
        settle()

        XCTAssertTrue(secondReportedDuringTheFirst.value, "the failed connect waited for the command holding the lock")
        guard case .communication? = secondResult.value else {
            XCTFail("The second bolus did not fail to connect: \(String(describing: secondResult.value))")
            return
        }
        XCTAssertEqual(link.writtenCommands, [CommandType.SET_BOLUS])
        XCTAssertEqual(pumpManager.state.bolusDose?.value, 0.05)
        XCTAssertEqual(pumpManager.state.bolusState, .inProgress)
    }

    // MARK: - A cancel waiting for the link

    func testCancelOfABolusOverByTheTimeItHasTheLinkDoesNotStopTheNextOne() throws {
        startAnsweredBolus()
        let release = holdCommandLock()
        let cancel = startCancel()
        XCTAssertEqual(pumpManager.state.bolusState, .canceling)

        link.notify("202211802800040d7b00ec000000000000")
        settle()
        XCTAssertEqual(pumpManager.state.bolusState, .noBolus, "the bolus it was asked for is over")
        XCTAssertNil(pumpManager.state.cancelingBolusSince)

        let next = UnfinalizedDose(units: 0.5, duration: 20, activationType: .automatic, insulinType: nil)
        next.noteAnswer(recordSequence: 124)
        pumpManager.withDoseReportLock { pumpManager.state.bolusDose = next }
        XCTAssertEqual(pumpManager.state.bolusState, .inProgress, "not shown as cancelled")

        release()
        guard case .success? = cancel() else {
            XCTFail("The cancel did not succeed")
            return
        }
        settle()

        XCTAssertEqual(link.writtenCommands, [CommandType.SET_BOLUS], "no CancelBolus")
        XCTAssertTrue(pumpManager.state.bolusDose === next)
        XCTAssertFalse(next.isFinished)

        link.notify(Self.completion(delivered: 10, record: 124))
        settle()
        link.script(CommandType.GET_RECORD, PatchBytes.bolusRecord(sequence: 123, patchId: 236, start: Date.now, amount: 2, delivered: 2))
        link.script(CommandType.GET_RECORD, PatchBytes.bolusRecord(sequence: 124, patchId: 236, start: Date.now, amount: 0.5, delivered: 0.45))
        syncRecords()

        let nextFinal = finals(of: reports(of: .bolus).first { $0.programmedUnits == 0.5 })
        XCTAssertFalse(nextFinal.isEmpty)
        XCTAssertEqual(nextFinal.first?.deliveredUnits ?? 0, 0.45, accuracy: 0.001, "by its record, not cancelled")
    }

    func testCancelOfABolusThatCompletedBeforeTheLinkWritesNothing() {
        startAnsweredBolus()
        let release = holdCommandLock()
        let cancel = startCancel()

        link.notify("202211802800040d7b00ec000000000000")
        settle()
        release()
        guard case .success? = cancel() else {
            XCTFail("The cancel did not succeed")
            return
        }
        settle()

        XCTAssertEqual(link.writtenCommands, [CommandType.SET_BOLUS])
        XCTAssertEqual(pumpManager.state.awaitingRecord.first?.snapshot.finishReason, .completed)
        XCTAssertEqual(pumpManager.state.bolusState, .noBolus)
    }

    func testTwoCancelsOfTheSameBolusWriteOneCancel() {
        startAnsweredBolus()
        link.script(CommandType.CANCEL_BOLUS, fragments: "0714040000004800")
        let release = holdCommandLock()
        let first = startCancel()
        let second = startCancel()
        XCTAssertEqual(pumpManager.state.bolusState, .canceling)

        release()
        guard case .success? = first(), case .success? = second() else {
            XCTFail("A cancel did not succeed")
            return
        }
        settle()

        XCTAssertEqual(link.writtenCommands, [CommandType.SET_BOLUS, CommandType.CANCEL_BOLUS])
        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertEqual(pumpManager.state.awaitingRecord.filter { $0.type == .bolus }.count, 1)
        XCTAssertEqual(pumpManager.state.awaitingRecord.first?.snapshot.finishReason, .cancelled)
        XCTAssertEqual(pumpManager.state.bolusState, .noBolus)
        XCTAssertNil(pumpManager.state.cancelingBolusSince)
    }

    func testCancelAskedWhileTheSetBolusIsOutStopsItOnceAnswered() {
        let bolus = sendBolusCancelledAsItIsOut(.fragments(["0f13280000007b00ec009786a8178900"]), cancelWritten: true)
        XCTAssertNil(bolus.error ?? nil)
        guard case .success? = bolus.cancel else {
            XCTFail("The cancel did not succeed")
            return
        }
        XCTAssertEqual(link.writtenCommands, [CommandType.SET_BOLUS, CommandType.CANCEL_BOLUS])
        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertEqual(pumpManager.state.awaitingRecord.first?.snapshot.finishReason, .cancelled)
    }

    func testCancelAskedWhileTheSetBolusIsOutWritesNothingOnceItFailed() {
        let bolus = sendBolusCancelledAsItIsOut(.failure(.invalidResponse(code: 8)), cancelWritten: false)
        XCTAssertNotNil(bolus.error ?? nil)
        guard case .success? = bolus.cancel else {
            XCTFail("The cancel did not succeed")
            return
        }
        XCTAssertEqual(link.writtenCommands, [CommandType.SET_BOLUS])
        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertEqual(pumpManager.state.bolusState, .noBolus)
    }

    func testCancelAskedWhileTheSetBolusIsOutStopsItWithItsAnswerLost() {
        let bolus = sendBolusCancelledAsItIsOut(.timeout, cancelWritten: true)
        XCTAssertTrue(isUncertainDelivery(bolus.error ?? nil))
        guard case .success? = bolus.cancel else {
            XCTFail("The cancel did not succeed")
            return
        }
        XCTAssertEqual(link.writtenCommands, [CommandType.SET_BOLUS, CommandType.CANCEL_BOLUS])
        XCTAssertNil(pumpManager.state.bolusDose)
    }

    func testCancelWithNoBolusKnownIsWrittenWithNoneRunning() {
        makeManager(activePatchState(patchId: 236, scheduledRate: 0.6, sequence: 122, reservoir: 168.6))
        link.script(CommandType.CANCEL_BOLUS, fragments: "0714040000004800")
        let release = holdCommandLock()
        let cancel = startCancel()
        XCTAssertEqual(pumpManager.state.bolusState, .noBolus, "not shown cancelling")
        XCTAssertNil(pumpManager.state.cancelingBolusSince)

        release()
        guard case .success? = cancel() else {
            XCTFail("The cancel did not succeed")
            return
        }
        XCTAssertEqual(link.writtenCommands, [CommandType.CANCEL_BOLUS])
    }

    func testCancelWithNoBolusKnownWritesNothingWithABolusOut() {
        makeManager(activePatchState(patchId: 236, scheduledRate: 0.6, sequence: 122, reservoir: 168.6))
        let release = holdCommandLock()
        let cancel = startCancel()
        pumpManager.withDoseReportLock {
            pumpManager.state.pendingBolus = PendingBolus(doseId: nil, units: 1, sentAt: Date.now, sequenceAtSend: 122, automatic: true)
        }

        release()
        guard case .success? = cancel() else {
            XCTFail("The cancel did not succeed")
            return
        }
        XCTAssertEqual(link.writtenCommands, [])
        pumpManager.withDoseReportLock { pumpManager.state.pendingBolus = nil }
    }

    func testCancelWithNoBolusKnownWritesNothingWithABolusRunning() {
        makeManager(activePatchState(patchId: 236, scheduledRate: 0.6, sequence: 122, reservoir: 168.6))
        let release = holdCommandLock()
        let cancel = startCancel()
        let running = UnfinalizedDose(units: 0.5, duration: 20, activationType: .automatic, insulinType: nil)
        pumpManager.withDoseReportLock { pumpManager.state.bolusDose = running }
        XCTAssertEqual(pumpManager.state.bolusState, .inProgress)

        release()
        guard case .success? = cancel() else {
            XCTFail("The cancel did not succeed")
            return
        }
        XCTAssertEqual(link.writtenCommands, [])
        XCTAssertTrue(pumpManager.state.bolusDose === running)
        XCTAssertFalse(running.isFinished)
        pumpManager.withDoseReportLock { pumpManager.state.bolusDose = nil }
    }
}
