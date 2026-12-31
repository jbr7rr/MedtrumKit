import LoopKit
@testable import MedtrumKit
import XCTest

final class ManagerTempBasalBackToBackScenarioTests: MedtrumManagerTestCase {
    static let patchId: UInt64 = 251
    static let start1 = patchTime(400_000_000)
    static let end1 = patchTime(400_001_200)
    static let end2 = patchTime(400_001_500)

    // MARK: - The command completes before the read

    func testReplacingATempBasalCompletesBeforeItsRecordIsAskedFor() throws {
        let first = runFirst()
        scriptReplacement(of: 1)
        link.script(CommandType.GET_RECORD, recordOfFirst(delivered: 0.35))

        let writtenAtCompletion = Locked<[UInt8]?>(nil)
        let outcome: PumpManagerError?? = completion(of: "enactTempBasal") { done in
            self.pumpManager.enactTempBasal(doseId: UUID(), unitsPerHour: 0.5, for: 30 * Self.minute) { error in
                writtenAtCompletion.value = self.link.writtenCommands
                done(error)
            }
        }
        XCTAssertNil(outcome ?? nil)
        settle()

        XCTAssertEqual(writtenAtCompletion.value, [CommandType.CANCEL_TEMP_BASAL, CommandType.SET_TEMP_BASAL])
        XCTAssertEqual(link.writtenCommands, [CommandType.CANCEL_TEMP_BASAL, CommandType.SET_TEMP_BASAL, CommandType.GET_RECORD])

        let open = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
        XCTAssertEqual(open.map(\.unitsPerHour), [1.2, 0.5])
        XCTAssertEqual(open.map(\.isMutable), [true, true])
        XCTAssertEqual(open.first?.endDate, open.last?.startDate, "ended exactly where the new one starts")

        let final = try XCTUnwrap(finals(of: open.first).first)
        XCTAssertEqual(final.startDate, first.startDate)
        XCTAssertEqual(final.deliveredUnits ?? 0, 0.35, accuracy: 0.001, "from its record")
        XCTAssertEqual(final.endDate, open.last?.startDate, "still ends where the new one starts")
        assertOneFinal(of: final)
        XCTAssertFalse(pumpManager.hasOpenTempBasalEnds)
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 131)
    }

    func testBolusRightAfterTheTempBasalIsNotHeldUpByItsRecord() {
        runFirst(patchId: 236)
        pumpManager.openTempBasalEndReadDelay = 1
        scriptReplacement(of: 1, patchId: 236)
        link.script(CommandType.SET_BOLUS, fragments: "0f13280000007b00ec009786a8178900")

        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        let started = Date.now
        XCTAssertNil(commandBolus(0.5, activationType: .automatic))
        let took = Date.now.timeIntervalSince(started)
        settle()

        XCTAssertLessThan(took, 1)
        XCTAssertEqual(link.writtenCommands, [CommandType.CANCEL_TEMP_BASAL, CommandType.SET_TEMP_BASAL, CommandType.SET_BOLUS])

        Thread.sleep(forTimeInterval: 1.5)
        settle()
        XCTAssertEqual(link.writtenCommands.last, CommandType.SET_BOLUS)
        XCTAssertTrue(pumpManager.hasOpenTempBasalEnds)
        XCTAssertTrue(reports(of: .tempBasal).filter { $0.unitsPerHour == 1.2 }.allSatisfy(\.isMutable))
    }

    func testHeartbeatRightAfterTheSetLeavesTheRecordToTheReadAfterTheCommand() throws {
        runFirst()
        pumpManager.openTempBasalEndReadDelay = 60
        scriptReplacement(of: 1)
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        heartbeat()
        XCTAssertEqual(link.writtenCommands, [CommandType.CANCEL_TEMP_BASAL, CommandType.SET_TEMP_BASAL], "no record read")
        XCTAssertTrue(pumpManager.hasOpenTempBasalEnds)

        Thread.sleep(forTimeInterval: 1)
        let bolusStart = Self.end1.addingTimeInterval(2)
        link.script(CommandType.SET_BOLUS, bolusAnswer(record: 133, start: bolusStart))
        let started = Date.now
        XCTAssertNil(commandBolus(0.5, activationType: .automatic))
        XCTAssertLessThan(Date.now.timeIntervalSince(started), 1)
        settle()
        XCTAssertEqual(link.writtenCommands, [CommandType.CANCEL_TEMP_BASAL, CommandType.SET_TEMP_BASAL, CommandType.SET_BOLUS])

        XCTAssertFalse(pumpManager.hasPendingRecordWork)
        advanceClock(by: 60)
        XCTAssertTrue(pumpManager.hasPendingRecordWork)

        link.notify(completion(delivered: 0.5, record: 133))
        settle()
        link.script(CommandType.GET_RECORD, recordOfFirst(delivered: 0.35))
        link.script(CommandType.GET_RECORD, scheduledSecond(sequence: 132, at: Self.end1))
        link.script(CommandType.GET_RECORD, PatchBytes.bolusRecord(
            sequence: 133, patchId: Self.patchId, start: bolusStart, amount: 0.5, delivered: 0.5
        ))
        heartbeat()

        XCTAssertEqual(link.writtenCommands.suffix(3), [CommandType.GET_RECORD, CommandType.GET_RECORD, CommandType.GET_RECORD])
        let final = try XCTUnwrap(finals(of: reports(of: .tempBasal).first { $0.unitsPerHour == 1.2 }).first)
        XCTAssertEqual(final.deliveredUnits ?? 0, 0.35, accuracy: 0.001, "from its record")
        XCTAssertFalse(pumpManager.hasOpenTempBasalEnds)
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 133)
    }

    func testWallClockSetBackAfterTheSetDoesNotHoldTheHeartbeatOff() {
        runFirst()
        pumpManager.openTempBasalEndReadDelay = 60
        scriptReplacement(of: 1)
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()
        XCTAssertFalse(pumpManager.hasPendingRecordWork)

        changeWallClock(by: -10 * Self.minute)
        XCTAssertTrue(pumpManager.hasPendingRecordWork)
    }

    // MARK: - Chains

    func testChainOfTwoGoesFinalInOrderFromTheirRecords() throws {
        let first = runFirst()
        scriptReplacement(of: 1)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()
        XCTAssertTrue(pumpManager.hasOpenTempBasalEnds)
        let second = pumpManager.state.basalDose

        scriptReplacement(of: 2)
        for answer in recordsThroughTheSecond(delivered: 0.05) {
            link.script(CommandType.GET_RECORD, answer)
        }
        XCTAssertNil(commandTempBasal(0.8, duration: 30 * Self.minute))
        settle()

        let reported = try XCTUnwrap(delegate.batches.dropFirst().first?.events.compactMap(\.dose))
            .sorted { $0.startDate < $1.startDate }
        XCTAssertEqual(reported.map(\.unitsPerHour), [1.2, 0.5, 0.8], "the second command's batch carries the chain")
        XCTAssertTrue(reported.allSatisfy(\.isMutable))
        XCTAssertEqual(reported[0].endDate, reported[1].startDate)
        XCTAssertEqual(reported[1].endDate, reported[2].startDate)

        let firstFinal = try XCTUnwrap(finals(of: reported[0]).first)
        let secondFinal = try XCTUnwrap(finals(of: reported[1]).first)
        XCTAssertEqual(firstFinal.startDate, first.startDate)
        XCTAssertEqual(firstFinal.deliveredUnits ?? 0, 0.35, accuracy: 0.001)
        XCTAssertEqual(secondFinal.startDate, second.startDate)
        XCTAssertEqual(secondFinal.deliveredUnits ?? 0, 0.05, accuracy: 0.001)
        XCTAssertLessThanOrEqual(batchIndex(ofFinal: firstFinal) ?? .max, batchIndex(ofFinal: secondFinal) ?? -1)
        XCTAssertFalse(pumpManager.hasOpenTempBasalEnds)
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 133)
    }

    func testChainOfThreeWithLateRecordsGoesFinalInOrderOnTheSync() throws {
        runFirst()
        scriptReplacement(of: 1)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        scriptReplacement(of: 2)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(0.8, duration: 30 * Self.minute))
        settle()

        link.deliverFullStatus(notification: running(rate: 0.8, from: Self.end2.addingTimeInterval(1), sequence: 134), duringReconnect: false)
        settle()
        let carried = try XCTUnwrap(delegate.batches.last?.events.compactMap(\.dose)).filter { $0.type == .tempBasal }
        XCTAssertEqual(Set(carried.map(\.unitsPerHour)), [1.2, 0.5, 0.8])
        XCTAssertTrue(carried.allSatisfy(\.isMutable))
        XCTAssertEqual(pumpManager.heartbeatSync(), .records, "the records are waited on - the heartbeat reads them")

        for answer in recordsThroughTheSecond(delivered: 0.05) + [.fragments(scheduledSecond(sequence: 134, at: Self.end2))] {
            link.script(CommandType.GET_RECORD, answer)
        }
        syncRecords()

        let ended = reports(of: .tempBasal).filter { $0.unitsPerHour == 1.2 || $0.unitsPerHour == 0.5 }
        let firstFinal = try XCTUnwrap(ended.first { $0.unitsPerHour == 1.2 && !$0.isMutable })
        let secondFinal = try XCTUnwrap(ended.first { $0.unitsPerHour == 0.5 && !$0.isMutable })
        XCTAssertEqual(firstFinal.deliveredUnits ?? 0, 0.35, accuracy: 0.001)
        XCTAssertEqual(secondFinal.deliveredUnits ?? 0, 0.05, accuracy: 0.001)
        XCTAssertLessThanOrEqual(batchIndex(ofFinal: firstFinal) ?? .max, batchIndex(ofFinal: secondFinal) ?? -1)
        XCTAssertEqual(pumpManager.state.basalDose.value, 0.8)
        XCTAssertFalse(pumpManager.hasOpenTempBasalEnds)
    }

    // MARK: - Records that never come

    func testRecordThatNeverComesLeavesItToOurEstimateAfterTheMaximumWait() throws {
        runFirst()
        scriptReplacement(of: 1)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        advanceClock(by: MedtrumPumpManager.openTempBasalEndMaximumWait - Self.minute)
        link.script(CommandType.GET_RECORD, .timeout)
        syncRecords()
        XCTAssertTrue(pumpManager.hasOpenTempBasalEnds)

        advanceClock(by: 2 * Self.minute)
        link.script(CommandType.GET_RECORD, .timeout)
        syncRecords()

        XCTAssertFalse(pumpManager.hasOpenTempBasalEnds)
        let open = try XCTUnwrap(reports(of: .tempBasal).first { $0.unitsPerHour == 1.2 })
        let final = try XCTUnwrap(finals(of: open).first)
        XCTAssertEqual(final.deliveredUnits ?? 0, 0.4, accuracy: 0.001, "by our estimate")
        XCTAssertEqual(final.endDate, open.endDate)
        XCTAssertEqual(uncertain.count, 0)
    }

    func testRecordSkippedLeavesItToOurEstimate() throws {
        runFirst()
        scriptReplacement(of: 1)
        link.script(CommandType.GET_RECORD, .garbled(recordOfFirst(delivered: 0.35)))
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()
        XCTAssertEqual(link.writtenCommands.filter { $0 == CommandType.GET_RECORD }.count, 1, "asked for once")
        XCTAssertLessThanOrEqual(link.writes.last?.timeout ?? .infinity, MedtrumPumpManager.tempBasalEndRecordTimeout)
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 130)
        XCTAssertTrue(pumpManager.hasOpenTempBasalEnds)

        link.script(CommandType.GET_RECORD, .garbled(recordOfFirst(delivered: 0.35)))
        link.script(CommandType.GET_RECORD, .garbled(recordOfFirst(delivered: 0.35)))
        link.script(CommandType.GET_RECORD, .fragments(scheduledSecond(sequence: 132, at: Self.end1)))
        syncRecords()

        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 132)
        XCTAssertFalse(pumpManager.hasOpenTempBasalEnds)
        let final = try XCTUnwrap(finals(of: reports(of: .tempBasal).first { $0.unitsPerHour == 1.2 }).first)
        XCTAssertEqual(final.deliveredUnits ?? 0, 0.4, accuracy: 0.001, "by our estimate")
    }

    // MARK: - What leaves a gap after them

    func testCancelAfterAChainFinalizesItFirst() throws {
        runFirst()
        scriptReplacement(of: 1)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()
        let batchesBefore = delegate.batches.count

        link.script(CommandType.CANCEL_TEMP_BASAL, cancelAnswer(record: 133, at: Self.end2))
        for answer in recordsThroughTheSecond(delivered: 0.05) {
            link.script(CommandType.GET_RECORD, answer)
        }
        XCTAssertNil(commandTempBasal(0, duration: 0))
        settle()

        XCTAssertEqual(delegate.batches.count, batchesBefore + 1)
        let batch = try XCTUnwrap(delegate.batches.last?.events.compactMap(\.dose))
        XCTAssertEqual(batch.map(\.type), [.tempBasal, .tempBasal, .basal])
        XCTAssertEqual(batch.map(\.isMutable), [false, false, false])
        XCTAssertEqual(batch[0].deliveredUnits ?? 0, 0.35, accuracy: 0.001)
        XCTAssertEqual(batch[1].deliveredUnits ?? 0, 0.05, accuracy: 0.001)
        XCTAssertEqual(batch[0].endDate, batch[1].startDate)
        XCTAssertEqual(batch[1].endDate, batch[2].startDate)
        XCTAssertFalse(pumpManager.hasOpenTempBasalEnds)
    }

    func testSuspendAfterAChainFinalizesItFirst() throws {
        runFirst()
        scriptReplacement(of: 1)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        for answer in recordsThroughTheSecond(delivered: 0.05) {
            link.script(CommandType.GET_RECORD, answer)
        }
        link.notify(halt(.suspended, at: Self.end2, newestRecord: 133))
        settle()

        let batch = try XCTUnwrap(delegate.batches.last?.events.compactMap(\.dose))
        XCTAssertEqual(batch.map(\.type), [.tempBasal, .tempBasal, .suspend])
        XCTAssertEqual(batch.map(\.isMutable), [false, false, false])
        XCTAssertEqual(batch[0].deliveredUnits ?? 0, 0.35, accuracy: 0.001)
        XCTAssertEqual(batch[1].deliveredUnits ?? 0, 0.05, accuracy: 0.001)
        XCTAssertEqual(batch[1].endDate, batch[2].startDate)
        XCTAssertEqual(pumpManager.state.basalDose.type, .suspend)
    }

    func testOcclusionAfterAChainFinalizesItFirst() throws {
        runFirst()
        scriptReplacement(of: 1)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        for answer in recordsThroughTheSecond(delivered: 0.05, endReason: .STOP_OCCLUSION) {
            link.script(CommandType.GET_RECORD, answer)
        }
        link.notify(halt(.occlusion, at: nil, newestRecord: 133))
        settle()

        let batch = try XCTUnwrap(delegate.batches.last?.events.compactMap(\.dose))
        XCTAssertEqual(batch.map(\.type), [.tempBasal, .tempBasal, .suspend])
        XCTAssertEqual(batch[0].deliveredUnits ?? 0, 0.35, accuracy: 0.001)
        XCTAssertEqual(batch[1].deliveredUnits ?? 0, 0.05, accuracy: 0.001, "from its record")
        XCTAssertFalse(pumpManager.hasOpenTempBasalEnds)
    }

    func testExpiryAfterAChainFinalizesItFirst() throws {
        runFirst()
        scriptReplacement(of: 1)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(0.5, duration: 5 * Self.minute))
        settle()

        let expiredAt = Self.end1.addingTimeInterval(301)
        link.script(CommandType.GET_RECORD, recordOfFirst(delivered: 0.35))
        link.script(CommandType.GET_RECORD, .fragments(scheduledSecond(sequence: 132, at: Self.end1)))
        link.script(CommandType.GET_RECORD, .fragments(recordOfSecond(delivered: 0.05, end: expiredAt)))
        link.notify(PatchBytes.basalNotification(type: .STANDARD, sequence: 133, patchId: Self.patchId, start: expiredAt, rate: 0.7))
        settle()

        let batch = try XCTUnwrap(delegate.batches.last?.events.compactMap(\.dose))
        XCTAssertEqual(batch.map(\.type), [.tempBasal, .tempBasal, .basal])
        XCTAssertEqual(batch.map(\.isMutable), [false, false, false])
        XCTAssertEqual(batch[0].deliveredUnits ?? 0, 0.35, accuracy: 0.001)
        XCTAssertFalse(pumpManager.hasOpenTempBasalEnds)
        XCTAssertEqual(pumpManager.state.basalDose.type, .basal)
    }

    func testUnansweredSetAfterAChainFinalizesItFromOurEstimateFirst() throws {
        runFirst()
        scriptReplacement(of: 1)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        link.script(CommandType.CANCEL_TEMP_BASAL, cancelAnswer(record: 133, at: Self.end2))
        link.script(CommandType.SET_TEMP_BASAL, .timeout)
        XCTAssertTrue(isUncertainDelivery(commandTempBasal(0.8, duration: 30 * Self.minute)))
        settle()

        XCTAssertEqual(link.writtenCommands.suffix(2), [CommandType.CANCEL_TEMP_BASAL, CommandType.SET_TEMP_BASAL])
        let batch = try XCTUnwrap(delegate.batches.last?.events.compactMap(\.dose))
        XCTAssertEqual(batch.map(\.type), [.tempBasal, .tempBasal, .basal])
        XCTAssertEqual(batch.map(\.isMutable), [false, false, false])
        XCTAssertEqual(batch[0].deliveredUnits ?? 0, 0.4, accuracy: 0.001, "by our estimate")
        XCTAssertFalse(pumpManager.hasOpenTempBasalEnds)
        XCTAssertNotNil(pumpManager.state.unconfirmedTempBasal)
    }

    func testAppKilledAsTheSetAfterAChainAwaitedItsAnswer() throws {
        runFirst()
        scriptReplacement(of: 1)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        link.script(CommandType.CANCEL_TEMP_BASAL, cancelAnswer(record: 133, at: Self.end2))
        let savedAtSet = Locked<PumpManager.RawStateValue?>(nil)
        link.script(CommandType.SET_TEMP_BASAL, .timeout) { [unowned self] in
            savedAtSet.value = delegate.savedState
        }
        _ = commandTempBasal(0.8, duration: 30 * Self.minute)
        settle()

        let restarted = try restart(from: savedAtSet.value)
        XCTAssertNotNil(restarted.state.unconfirmedTempBasal)
        XCTAssertFalse(restarted.hasOpenTempBasalEnds)
        restarted.emitPumpEvents([])
        settle()

        let batch = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
        XCTAssertEqual(batch.filter { $0.type == .tempBasal }.map(\.unitsPerHour), [1.2, 0.5])
        XCTAssertTrue(batch.filter { $0.type == .tempBasal }.allSatisfy { !$0.isMutable })
        XCTAssertEqual(batch.filter { $0.type == .basal }.count, 1)
    }

    // MARK: - Restarts, patch changes, midnight

    func testRestartWithAChainKeepsItOpenAndReadsItsRecords() throws {
        runFirst()
        scriptReplacement(of: 1)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()
        scriptReplacement(of: 2)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(0.8, duration: 30 * Self.minute))
        settle()

        let restarted = try restart(from: delegate.savedState)
        restarted.emitPumpEvents([])
        settle()
        let first = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose)).sorted { $0.startDate < $1.startDate }
        XCTAssertEqual(first.map(\.unitsPerHour), [1.2, 0.5, 0.8])
        XCTAssertTrue(first.allSatisfy(\.isMutable))
        XCTAssertEqual(first[0].endDate, first[1].startDate)
        XCTAssertEqual(first[1].endDate, first[2].startDate)

        for answer in recordsThroughTheSecond(delivered: 0.05) + [.fragments(scheduledSecond(sequence: 134, at: Self.end2))] {
            link.script(CommandType.GET_RECORD, answer)
        }
        syncRecords()

        XCTAssertFalse(restarted.hasOpenTempBasalEnds)
        XCTAssertEqual(finals(of: first[0]).first?.deliveredUnits ?? 0, 0.35, accuracy: 0.001)
        XCTAssertEqual(finals(of: first[1]).first?.deliveredUnits ?? 0, 0.05, accuracy: 0.001)
    }

    func testDeactivationWithAChainFinalizesItInOrder() throws {
        runFirst()
        scriptReplacement(of: 1)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        link.script(CommandType.GET_RECORD, recordOfFirst(delivered: 0.35))
        link.script(CommandType.GET_RECORD, .fragments(scheduledSecond(sequence: 132, at: Self.end1)))
        link.script(
            CommandType.STOP_PATCH,
            PatchBytes.answer(command: CommandType.STOP_PATCH, body: UInt64(10).toData(length: 2) + Self.patchId.toData(length: 2))
        )
        let result: MedtrumDeactivatePatchResult? = completion(of: "deactivatePatch") { done in
            self.pumpManager.deactivatePatch(done)
        }
        settle()
        guard case .success? = result else {
            XCTFail("Not deactivated: \(String(describing: result))")
            return
        }

        let old = try XCTUnwrap(reports(of: .tempBasal).first { $0.unitsPerHour == 1.2 && !$0.isMutable })
        XCTAssertEqual(old.deliveredUnits ?? 0, 0.35, accuracy: 0.001, "from its record, read before the stop")
        assertOneFinal(of: reports(of: .tempBasal).first { $0.unitsPerHour == 0.5 })
        XCTAssertFalse(pumpManager.hasOpenTempBasalEnds)
    }

    func testForcedDeactivationWithAChainFinalizesItFromOurEstimate() throws {
        runFirst()
        scriptReplacement(of: 1)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        pumpManager.forceDeactivatePatch()
        settle()

        let batch = try XCTUnwrap(delegate.batches.last?.events.compactMap(\.dose))
        XCTAssertEqual(batch.map(\.type), [.tempBasal, .tempBasal, .suspend])
        XCTAssertEqual(batch.map(\.isMutable), [false, false, false])
        XCTAssertEqual(batch[0].endDate, batch[1].startDate)
        XCTAssertFalse(pumpManager.hasOpenTempBasalEnds)
    }

    func testTempBasalSplitAtMidnightEndedBackToBackIsFinalizedFromBothHalves() throws {
        runFirst()
        let midnight = Self.start1.addingTimeInterval(600)
        pumpManager.state.patchUTCOffset = 24 * Self.hour - midnight.timeIntervalSince1970.truncatingRemainder(dividingBy: 24 * Self.hour)

        link.script(CommandType.CANCEL_TEMP_BASAL, cancelAnswer(record: 132, at: Self.end1))
        link.script(CommandType.SET_TEMP_BASAL, setAnswer(rate: 0.5, record: 133, at: Self.end1.addingTimeInterval(1)))
        link.script(CommandType.GET_RECORD, PatchBytes.basalRecord(
            sequence: 131, patchId: Self.patchId, type: .ABSOLUTE_TEMP, start: Self.start1, end: midnight, rate: 1.2, delivered: 0.15
        ))
        link.script(CommandType.GET_RECORD, PatchBytes.basalRecord(
            sequence: 132, patchId: Self.patchId, type: .ABSOLUTE_TEMP, start: midnight, end: Self.end1, rate: 1.2, delivered: 0.2
        ))
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        let final = try XCTUnwrap(finals(of: reports(of: .tempBasal).first { $0.unitsPerHour == 1.2 }).first)
        XCTAssertEqual(final.deliveredUnits ?? 0, 0.35, accuracy: 0.001, "both halves")
        XCTAssertEqual(final.endDate, pumpManager.state.basalDose.startDate)
        XCTAssertFalse(pumpManager.hasOpenTempBasalEnds)
    }

    func testTempBasalSplitAtMidnightWhoseFirstHalfWasReadWhileItRanIsFinalizedFromBoth() throws {
        runFirst(sequence: 130)
        let midnight = Self.start1.addingTimeInterval(600)
        pumpManager.state.patchUTCOffset = 24 * Self.hour - midnight.timeIntervalSince1970.truncatingRemainder(dividingBy: 24 * Self.hour)
        pumpManager.state.currentSequenceNumber = 131
        link.script(CommandType.GET_RECORD, PatchBytes.basalRecord(
            sequence: 131, patchId: Self.patchId, type: .ABSOLUTE_TEMP, start: Self.start1, end: midnight, rate: 1.2, delivered: 0.15
        ))
        syncRecords()
        XCTAssertEqual(pumpManager.state.basalDose.snapshot.recordedParts.map(\.sequence), [131])

        link.script(CommandType.CANCEL_TEMP_BASAL, cancelAnswer(record: 132, at: Self.end1))
        link.script(CommandType.SET_TEMP_BASAL, setAnswer(rate: 0.5, record: 133, at: Self.end1.addingTimeInterval(1)))
        link.script(CommandType.GET_RECORD, PatchBytes.basalRecord(
            sequence: 132, patchId: Self.patchId, type: .ABSOLUTE_TEMP, start: midnight, end: Self.end1, rate: 1.2, delivered: 0.2
        ))
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        let final = try XCTUnwrap(finals(of: reports(of: .tempBasal).first { $0.unitsPerHour == 1.2 }).first)
        XCTAssertEqual(final.deliveredUnits ?? 0, 0.35, accuracy: 0.001, "both halves")
        XCTAssertFalse(pumpManager.hasOpenTempBasalEnds)
    }

    func testOldSegmentShownAfterItEndedBackToBackIsNotWarnedOf() {
        runFirst()
        scriptReplacement(of: 1)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        link.notify(running(rate: 1.2, from: Self.start1, sequence: 132))
        settle()

        XCTAssertEqual(uncertainDeliveryErrors, 0)
        XCTAssertEqual(pumpManager.state.basalDose.value, 0.5)
        XCTAssertTrue(pumpManager.hasOpenTempBasalEnds)
    }

    // MARK: - At the same rate

    func testSameRateChainCancelledFinalizesEachFromItsOwnRecord() throws {
        runFirst()
        scriptReplacement(of: 1, rate: 1.2)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(1.2, duration: 30 * Self.minute))
        settle()

        link.script(CommandType.CANCEL_TEMP_BASAL, cancelAnswer(record: 133, at: Self.end2))
        for answer in recordsThroughTheSecond(delivered: 0.1, rate: 1.2) {
            link.script(CommandType.GET_RECORD, answer)
        }
        XCTAssertNil(commandTempBasal(0, duration: 0))
        settle()

        let batch = try XCTUnwrap(delegate.batches.last?.events.compactMap(\.dose))
        XCTAssertEqual(batch.map(\.type), [.tempBasal, .tempBasal, .basal])
        XCTAssertEqual(batch[0].deliveredUnits ?? 0, 0.35, accuracy: 0.001, "the first one's record, not our estimate")
        XCTAssertEqual(batch[1].deliveredUnits ?? 0, 0.1, accuracy: 0.001, "the second one's record")
        XCTAssertEqual(pumpManager.recordStore.records.filter { $0.outcome?.hasPrefix("finalized temp basal") == true }.map(\.id).sorted(), [131, 133])
    }

    func testSameRateChainSuspendedFinalizesEachFromItsOwnRecord() throws {
        runFirst()
        scriptReplacement(of: 1, rate: 1.2)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(1.2, duration: 30 * Self.minute))
        settle()

        for answer in recordsThroughTheSecond(delivered: 0.1, rate: 1.2) {
            link.script(CommandType.GET_RECORD, answer)
        }
        link.notify(halt(.suspended, at: Self.end2, newestRecord: 133))
        settle()

        let batch = try XCTUnwrap(delegate.batches.last?.events.compactMap(\.dose))
        XCTAssertEqual(batch.map(\.type), [.tempBasal, .tempBasal, .suspend])
        XCTAssertEqual(batch[0].deliveredUnits ?? 0, 0.35, accuracy: 0.001)
        XCTAssertEqual(batch[1].deliveredUnits ?? 0, 0.1, accuracy: 0.001)
    }

    func testSameRateChainExpiredFinalizesEachFromItsOwnRecord() throws {
        runFirst()
        scriptReplacement(of: 1, rate: 1.2)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(1.2, duration: 5 * Self.minute))
        settle()

        let expiredAt = Self.end1.addingTimeInterval(301)
        for answer in recordsThroughTheSecond(delivered: 0.1, rate: 1.2, end: expiredAt) {
            link.script(CommandType.GET_RECORD, answer)
        }
        link.notify(PatchBytes.basalNotification(type: .STANDARD, sequence: 134, patchId: Self.patchId, start: expiredAt, rate: 0.7))
        settle()

        XCTAssertEqual(link.writtenCommands.filter { $0 == CommandType.GET_RECORD }.count, 4, "1 timed out, 131 - 133: 134 left to the sync")
        let batch = try XCTUnwrap(delegate.batches.last?.events.compactMap(\.dose))
        XCTAssertEqual(batch.map(\.type), [.tempBasal, .tempBasal, .basal])
        XCTAssertEqual(batch[0].deliveredUnits ?? 0, 0.35, accuracy: 0.001)
        XCTAssertEqual(batch[1].deliveredUnits ?? 0, 0.1, accuracy: 0.001)
    }

    func testSameRateTwoApartFinalizesEachFromItsOwnRecord() throws {
        runFirst()
        scriptReplacement(of: 1)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        scriptReplacement(of: 2, rate: 1.2)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(1.2, duration: 30 * Self.minute))
        settle()

        let end3 = Self.end2.addingTimeInterval(300)
        link.script(CommandType.CANCEL_TEMP_BASAL, cancelAnswer(record: 135, at: end3))
        for answer in recordsThroughTheSecond(delivered: 0.05) {
            link.script(CommandType.GET_RECORD, answer)
        }
        link.script(CommandType.GET_RECORD, scheduledSecond(sequence: 134, at: Self.end2))
        link.script(CommandType.GET_RECORD, PatchBytes.basalRecord(
            sequence: 135, patchId: Self.patchId, type: .ABSOLUTE_TEMP, start: Self.end2.addingTimeInterval(1), end: end3, rate: 1.2, delivered: 0.1
        ))
        XCTAssertNil(commandTempBasal(0, duration: 0))
        settle()

        let finals = reports(of: .tempBasal).filter { !$0.isMutable }.sorted { $0.startDate < $1.startDate }
        XCTAssertEqual(finals.map(\.unitsPerHour), [1.2, 0.5, 1.2])
        XCTAssertEqual(finals.map { $0.deliveredUnits ?? -1 }, [0.35, 0.05, 0.1])
    }

    // MARK: - The patch had stopped it before the cancel

    func testTempBasalThePatchHadStoppedBeforeTheCancelLeavesTheGapToTheSchedule() throws {
        let first = runFirst()
        let stoppedAt = Self.end1.addingTimeInterval(-300)
        link.script(CommandType.CANCEL_TEMP_BASAL, cancelAnswer(record: 131, at: stoppedAt))
        link.script(CommandType.SET_TEMP_BASAL, setAnswer(rate: 0.5, record: 132, at: Self.end1.addingTimeInterval(1)))
        link.script(CommandType.GET_RECORD, recordOfFirst(delivered: 0.3, end: stoppedAt))
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        XCTAssertEqual(link.writtenCommands, [CommandType.CANCEL_TEMP_BASAL, CommandType.SET_TEMP_BASAL, CommandType.GET_RECORD])
        XCTAssertEqual(delegate.batches.count, 1, "never mutable once ended")
        let batch = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
        XCTAssertEqual(batch.map(\.unitsPerHour), [1.2, 0.5])
        XCTAssertEqual(batch[0].isMutable, false)
        XCTAssertEqual(batch[0].deliveredUnits ?? 0, 0.3, accuracy: 0.001)
        XCTAssertEqual(batch[0].endDate.timeIntervalSince(first.startDate), 900, accuracy: 0.5, "its record's duration")
        XCTAssertEqual(batch[1].startDate.timeIntervalSince(batch[0].endDate), 300, accuracy: 1, "the schedule's, for the host to fill")
        XCTAssertFalse(pumpManager.hasOpenTempBasalEnds)
    }

    func testTempBasalThePatchHadStoppedBeforeACancelToTheScheduleEndsAtItsRecord() throws {
        let first = runFirst()
        let stoppedAt = Self.end1.addingTimeInterval(-300)
        link.script(CommandType.CANCEL_TEMP_BASAL, cancelAnswer(record: 131, at: stoppedAt))
        link.script(CommandType.GET_RECORD, recordOfFirst(delivered: 0.3, end: stoppedAt))
        XCTAssertNil(commandTempBasal(0, duration: 0))
        settle()

        let batch = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
        XCTAssertEqual(batch.map(\.type), [.tempBasal, .basal])
        XCTAssertEqual(batch[0].deliveredUnits ?? 0, 0.3, accuracy: 0.001)
        XCTAssertEqual(batch[0].endDate.timeIntervalSince(first.startDate), 900, accuracy: 0.5)
        XCTAssertEqual(batch[1].startDate.timeIntervalSince(batch[0].endDate), 300, accuracy: 1)
    }

    func testTempBasalThePatchHadStoppedIsFoundWithThePatchClockAnHourAhead() throws {
        try assertStoppedBeforeTheCancel(patchAhead: 3600, cancelOnly: false)
    }

    func testTempBasalThePatchHadStoppedIsFoundWithThePatchClockAnHourBehind() throws {
        try assertStoppedBeforeTheCancel(patchAhead: -3600, cancelOnly: false)
    }

    func testTempBasalThePatchHadStoppedIsFoundOnACancelWithThePatchClockAnHourAhead() throws {
        try assertStoppedBeforeTheCancel(patchAhead: 3600, cancelOnly: true)
    }

    func testTempBasalThePatchHadStoppedIsFoundOnACancelWithThePatchClockAnHourBehind() throws {
        try assertStoppedBeforeTheCancel(patchAhead: -3600, cancelOnly: true)
    }

    private func assertStoppedBeforeTheCancel(patchAhead: TimeInterval, cancelOnly: Bool, line: UInt = #line) throws {
        let first = runFirst(patchAhead: patchAhead)
        let stoppedAt = Self.end1.addingTimeInterval(-300)
        link.script(CommandType.CANCEL_TEMP_BASAL, cancelAnswer(record: 131, at: stoppedAt))
        if !cancelOnly {
            link.script(CommandType.SET_TEMP_BASAL, setAnswer(rate: 0.5, record: 132, at: Self.end1.addingTimeInterval(1)))
        }
        link.script(CommandType.GET_RECORD, recordOfFirst(delivered: 0.3, end: stoppedAt))
        XCTAssertNil(cancelOnly ? commandTempBasal(0, duration: 0) : commandTempBasal(0.5, duration: 30 * Self.minute), line: line)
        settle()

        let batch = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose), line: line)
        XCTAssertEqual(batch.first?.isMutable, false, "never mutable once ended", line: line)
        XCTAssertEqual(batch.first?.deliveredUnits ?? 0, 0.3, accuracy: 0.001, line: line)
        XCTAssertEqual(batch.first.map { $0.endDate.timeIntervalSince(first.startDate) } ?? 0, 900, accuracy: 0.5, line: line)
        XCTAssertEqual(batch.last.map { $0.startDate.timeIntervalSince(batch[0].endDate) } ?? 0, 300, accuracy: 5, line: line)
    }

    func testTempBasalReplacedWithThePatchClockMinutesAheadEndsBackToBack() throws {
        try assertReplacedBackToBack(patchAhead: 300)
    }

    func testTempBasalReplacedWithThePatchClockMinutesBehindEndsBackToBack() throws {
        try assertReplacedBackToBack(patchAhead: -300)
    }

    private func assertReplacedBackToBack(patchAhead: TimeInterval) throws {
        do {
            let first = runFirst(patchAhead: patchAhead)
            scriptReplacement(of: 1)
            link.script(CommandType.GET_RECORD, recordOfFirst(delivered: 0.35))
            XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
            settle()

            let open = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
            XCTAssertEqual(open.map(\.isMutable), [true, true], "back to back, skew \(patchAhead)")
            let final = try XCTUnwrap(finals(of: open.first).first)
            XCTAssertEqual(final.endDate, open.last?.startDate)
            XCTAssertEqual(final.endDate.timeIntervalSince(first.startDate), 1200, accuracy: 5)
            XCTAssertEqual(final.deliveredUnits ?? 0, 0.35, accuracy: 0.001)
        }
    }

    func testTempBasalCancelledWithThePatchClockMinutesAheadRunsToTheCancel() throws {
        try assertCancelledToTheCancel(patchAhead: 300)
    }

    func testTempBasalCancelledWithThePatchClockMinutesBehindRunsToTheCancel() throws {
        try assertCancelledToTheCancel(patchAhead: -300)
    }

    private func assertCancelledToTheCancel(patchAhead: TimeInterval) throws {
        do {
            let first = runFirst(patchAhead: patchAhead)
            link.script(CommandType.CANCEL_TEMP_BASAL, cancelAnswer(record: 131, at: Self.end1))
            link.script(CommandType.GET_RECORD, recordOfFirst(delivered: 0.35))
            XCTAssertNil(commandTempBasal(0, duration: 0))
            settle()

            let batch = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
            XCTAssertEqual(batch.map(\.type), [.tempBasal, .basal])
            XCTAssertEqual(batch[0].endDate, batch[1].startDate)
            XCTAssertEqual(batch[0].endDate.timeIntervalSince(first.startDate), 1200, accuracy: 5, "skew \(patchAhead)")
            XCTAssertEqual(batch[0].deliveredUnits ?? 0, 0.35, accuracy: 0.001)
        }
    }

    func testTempBasalThePatchRanNoTimeIsNotEndedAtItsStart() throws {
        let first = runFirst()
        link.script(CommandType.CANCEL_TEMP_BASAL, cancelAnswer(record: 131, at: Self.start1))
        link.script(CommandType.GET_RECORD, recordOfFirst(delivered: 0, end: Self.start1))
        XCTAssertNil(commandTempBasal(0, duration: 0))
        settle()

        let batch = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
        XCTAssertEqual(batch.map(\.type), [.tempBasal, .basal])
        XCTAssertEqual(batch[0].endDate.timeIntervalSince(first.startDate), 1200, accuracy: 5)
        XCTAssertEqual(batch[0].endDate, batch[1].startDate)
        XCTAssertEqual(batch[0].deliveredUnits ?? 1, 0, accuracy: 0.001)
    }

    func testTempBasalEndedBackToBackWithAnAdoptedPatchStartEndsWhereTheNextOneStarts() throws {
        let state = activePatchState(patchId: Self.patchId, scheduledRate: 0.7, sequence: 130, reservoir: 150)
        var raw = runningTempBasal(rate: 1.2, startedAgo: 20 * Self.minute, duration: 30 * Self.minute, pumpStartTime: Self.start1).rawValue
        raw["firstSegmentUncertain"] = true
        let first = try XCTUnwrap(UnfinalizedDose(rawValue: raw))
        state.basalDose = first
        state.basalState = .tempBasal
        state.lastSegmentStart = Self.start1
        alignPatchClock(state, patchTime: Self.end1)
        makeManager(state)

        let stoppedAt = Self.end1.addingTimeInterval(-300)
        link.script(CommandType.CANCEL_TEMP_BASAL, cancelAnswer(record: 131, at: stoppedAt))
        link.script(CommandType.SET_TEMP_BASAL, setAnswer(rate: 0.5, record: 132, at: Self.end1.addingTimeInterval(1)))
        link.script(CommandType.GET_RECORD, recordOfFirst(delivered: 0.3, end: stoppedAt))
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        let open = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
        XCTAssertEqual(open.map(\.isMutable), [true, true])
        let final = try XCTUnwrap(finals(of: open.first).first)
        XCTAssertEqual(final.deliveredUnits ?? 0, 0.3, accuracy: 0.001)
        XCTAssertEqual(final.endDate, open.last?.startDate)
        XCTAssertGreaterThan(final.endDate.timeIntervalSince(first.startDate), 1100)
    }

    func testTempBasalCancelledWithAnAdoptedPatchStartEndsAtTheCancel() throws {
        let state = activePatchState(patchId: Self.patchId, scheduledRate: 0.7, sequence: 130, reservoir: 150)
        var raw = runningTempBasal(rate: 1.2, startedAgo: 20 * Self.minute, duration: 30 * Self.minute, pumpStartTime: Self.start1).rawValue
        raw["firstSegmentUncertain"] = true
        let first = try XCTUnwrap(UnfinalizedDose(rawValue: raw))
        state.basalDose = first
        state.basalState = .tempBasal
        state.lastSegmentStart = Self.start1
        alignPatchClock(state, patchTime: Self.end1)
        makeManager(state)

        let stoppedAt = Self.end1.addingTimeInterval(-300)
        link.script(CommandType.CANCEL_TEMP_BASAL, cancelAnswer(record: 131, at: stoppedAt))
        link.script(CommandType.GET_RECORD, recordOfFirst(delivered: 0.3, end: stoppedAt))
        XCTAssertNil(commandTempBasal(0, duration: 0))
        settle()

        let batch = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
        XCTAssertEqual(batch.map(\.type), [.tempBasal, .basal])
        XCTAssertEqual(batch[0].endDate, batch[1].startDate, "at the cancel, not its records' end")
        XCTAssertEqual(batch[0].deliveredUnits ?? 0, 0.3, accuracy: 0.001)
    }

    func testTempBasalWhoseCommandWentOutWellBeforeItsAnswerIsNotTakenAsStoppedBefore() throws {
        let state = activePatchState(patchId: Self.patchId, scheduledRate: 0.7, sequence: 130, reservoir: 150)
        var raw = runningTempBasal(rate: 1.2, startedAgo: 20 * Self.minute, duration: 30 * Self.minute, pumpStartTime: Self.start1).rawValue
        raw["sentAt"] = (raw["startDate"] as? Date)?.addingTimeInterval(-30)
        state.basalDose = try XCTUnwrap(UnfinalizedDose(rawValue: raw))
        state.basalState = .tempBasal
        state.lastSegmentStart = Self.start1
        alignPatchClock(state, patchTime: Self.end1)
        makeManager(state)

        scriptReplacement(of: 1)
        link.script(CommandType.GET_RECORD, recordOfFirst(delivered: 0.35))
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        let open = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
        XCTAssertEqual(open.map(\.isMutable), [true, true], "back to back")
        XCTAssertEqual(finals(of: open.first).first?.endDate, open.last?.startDate)
    }

    func testUnansweredSetAfterACancelTheOldOneHadStoppedBeforeEndsItThere() throws {
        let first = runFirst()
        link.script(CommandType.CANCEL_TEMP_BASAL, cancelAnswer(record: 131, at: Self.end1.addingTimeInterval(-300)))
        link.script(CommandType.SET_TEMP_BASAL, .timeout)
        XCTAssertTrue(isUncertainDelivery(commandTempBasal(0.5, duration: 30 * Self.minute)))
        settle()

        XCTAssertEqual(link.writtenCommands, [CommandType.CANCEL_TEMP_BASAL, CommandType.SET_TEMP_BASAL])
        let batch = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
        XCTAssertEqual(batch.map(\.type), [.tempBasal, .basal])
        XCTAssertEqual(batch[0].endDate.timeIntervalSince(first.startDate), 900, accuracy: 0.5)
        XCTAssertEqual(batch[0].deliveredUnits ?? 0, 0.3, accuracy: 0.001, "1.2 U/h × 900 s, by our estimate")
        XCTAssertEqual(batch[1].startDate.timeIntervalSince(batch[0].endDate), 300, accuracy: 1)
    }

    func testTempBasalEndedSecondsBeforeTheCancelOnThePatchClockIsStillBackToBack() throws {
        runFirst(patchAhead: 3)
        scriptReplacement(of: 1)
        link.script(CommandType.GET_RECORD, recordOfFirst(delivered: 0.35))
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        let open = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
        XCTAssertEqual(open.map(\.isMutable), [true, true])
        let final = try XCTUnwrap(finals(of: open.first).first)
        XCTAssertEqual(final.endDate, open.last?.startDate)
        XCTAssertEqual(final.deliveredUnits ?? 0, 0.35, accuracy: 0.001)
    }
}
