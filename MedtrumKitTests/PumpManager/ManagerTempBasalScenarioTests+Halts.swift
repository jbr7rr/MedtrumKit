import LoopKit
@testable import MedtrumKit
import XCTest

extension ManagerTempBasalScenarioTests {
    // MARK: - A halt naming no record

    func testHaltWithABasalFieldOfTypeNoneOnlyItsTypeByteNamesTheRecordsToRead() throws {
        let tempBasal = runTempBasalTheReservoirRunsDryOn()
        scriptRecordOfTheTempBasalTheReservoirRanDryOn()
        link.notify("6228130000006b061201040100000000000000")
        settle()

        XCTAssertEqual(link.writtenCommands, [CommandType.GET_RECORD])
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 1641)
        XCTAssertNil(pumpManager.pendingTempBasalEnd)
        let doses = try XCTUnwrap(firstDosesReported())
        XCTAssertEqual(doses.map(\.type), [.tempBasal, .suspend])
        XCTAssertEqual(doses.first?.startDate, tempBasal.startDate)
        XCTAssertEqual(doses.first?.isMutable, false)
        XCTAssertEqual(doses.first?.deliveredUnits ?? 0, 0.25, accuracy: 0.001, "from record 1641")
    }

    func testHaltNamingNoRecordWaitsForTheFullStatusThatNamesIt() throws {
        let tempBasal = runTempBasalTheReservoirRunsDryOn()
        link.notify("6200520401000000000000000010")
        settle()

        XCTAssertEqual(link.writtenCommands, [])
        XCTAssertNil(firstDosesReported(), "nothing reported before its final")
        XCTAssertEqual(pumpManager.pendingTempBasalEnd?.awaitsRecord, true)
        XCTAssertEqual(pumpManager.state.basalDose.type, .suspend)
        XCTAssertEqual(pumpManager.heartbeatSync(), .full, "asked for at once, the status fresh")

        link.notify("620012040100000000000000")
        settle()
        XCTAssertEqual(link.writtenCommands, [])
        XCTAssertNil(firstDosesReported())
        XCTAssertEqual(pumpManager.pendingTempBasalEnd?.awaitsRecord, true)

        scriptRecordOfTheTempBasalTheReservoirRanDryOn()
        link.deliverFullStatus(Self.fullStatusAfterTheReservoirRanDry)
        settle()

        XCTAssertEqual(link.writtenCommands, [CommandType.GET_RECORD])
        XCTAssertNil(pumpManager.pendingTempBasalEnd)
        let doses = try XCTUnwrap(firstDosesReported())
        XCTAssertEqual(doses.map(\.type), [.tempBasal, .suspend])
        XCTAssertEqual(doses.first?.startDate, tempBasal.startDate)
        XCTAssertEqual(doses.first?.isMutable, false)
        XCTAssertEqual(doses.first?.deliveredUnits ?? 0, 0.25, accuracy: 0.001, "from record 1641, STOP_EMPTY")

        scriptRecordsAfterTheTempBasalTheReservoirRanDryOn()
        syncRecords()
        XCTAssertEqual(link.writtenCommands, [CommandType.GET_RECORD, CommandType.GET_RECORD, CommandType.GET_RECORD])
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 1643)
        XCTAssertEqual(oneFinal(of: doses.first)?.deliveredUnits ?? 0, 0.25, accuracy: 0.001)
        XCTAssertEqual(pumpManager.recordStore.records.first { $0.id == 1641 }?.outcome, "finalized temp basal \(tempBasal.startDate)")
    }

    func testHaltNamingNoRecordGoesFinalFromOurEstimateOnceTheWaitIsUp() throws {
        let wait = MedtrumPumpManager.tempBasalEndRecordWait
        MedtrumPumpManager.tempBasalEndRecordWait = 0.5
        addTeardownBlock { MedtrumPumpManager.tempBasalEndRecordWait = wait }

        let tempBasal = runTempBasalTheReservoirRunsDryOn()
        link.notify("6200520401000000000000000010")
        settle()
        XCTAssertNotNil(pumpManager.pendingTempBasalEnd, "not yet")

        XCTAssertTrue(giveTime(timeout: 5) { self.pumpManager.pendingTempBasalEnd == nil }, "given up on")
        settle()

        XCTAssertEqual(link.writtenCommands, [])
        let doses = try XCTUnwrap(firstDosesReported())
        XCTAssertEqual(doses.map(\.type), [.tempBasal, .suspend])
        XCTAssertEqual(doses.first?.startDate, tempBasal.startDate)
        XCTAssertEqual(doses.first?.isMutable, false)
        XCTAssertEqual(doses.first?.deliveredUnits ?? 0, 0.25, accuracy: 0.051, "by our estimate, 4.6 U/h for 185 s")
        XCTAssertNotNil(oneFinal(of: doses.first))
        XCTAssertTrue(pumpManager.state.heldBasalDoses.isEmpty)

        link.deliverFullStatus(Self.fullStatusAfterTheReservoirRanDry)
        settle()
        XCTAssertEqual(link.writtenCommands, [])
        XCTAssertNotNil(oneFinal(of: doses.first))
    }

    func testDeactivationWhileAHaltWaitsForItsRecordAsksForItAndReportsTheFinalByIt() throws {
        let tempBasal = runTempBasalTheReservoirRunsDryOn()
        link.notify("6200520401000000000000000010")
        settle()
        XCTAssertEqual(pumpManager.pendingTempBasalEnd?.awaitsRecord, true)

        link.script(CommandType.SYNCHRONIZE, Self.fullStatusAfterTheReservoirRanDry)
        scriptRecordOfTheTempBasalTheReservoirRanDryOn()
        scriptRecordsAfterTheTempBasalTheReservoirRanDryOn()
        XCTAssertEqual(deactivateThePatchTheReservoirRanDryOn(), true)

        XCTAssertNil(pumpManager.pendingTempBasalEnd)
        XCTAssertEqual(
            link.writtenCommands,
            [CommandType.SYNCHRONIZE, CommandType.GET_RECORD, CommandType.GET_RECORD, CommandType.GET_RECORD, CommandType.STOP_PATCH]
        )
        let final = oneFinal(of: reports(of: .tempBasal).first { $0.startDate == tempBasal.startDate })
        XCTAssertEqual(final?.deliveredUnits ?? 0, 0.25, accuracy: 0.001, "from record 1641")
        XCTAssertEqual(Set(reports(of: .suspend).map(\.syncIdentifier)).count, 1, "the halt's, no second one")
    }

    func testDeactivationWhileAHaltWaitsForItsRecordReportsTheFinalOnce() throws {
        let wait = MedtrumPumpManager.tempBasalEndRecordWait
        MedtrumPumpManager.tempBasalEndRecordWait = 0.5
        addTeardownBlock { MedtrumPumpManager.tempBasalEndRecordWait = wait }

        let tempBasal = runTempBasalTheReservoirRunsDryOn()
        link.notify("6200520401000000000000000010")
        settle()
        XCTAssertNotNil(pumpManager.pendingTempBasalEnd)

        link.script(CommandType.SYNCHRONIZE, .timeout)
        XCTAssertEqual(deactivateThePatchTheReservoirRanDryOn(), true)

        XCTAssertNil(pumpManager.pendingTempBasalEnd)
        XCTAssertEqual(link.writtenCommands, [CommandType.SYNCHRONIZE, CommandType.STOP_PATCH])
        let final = oneFinal(of: reports(of: .tempBasal).first { $0.startDate == tempBasal.startDate })
        XCTAssertEqual(final?.deliveredUnits ?? 0, 0.25, accuracy: 0.051, "by our estimate, 4.6 U/h for 185 s")
        XCTAssertEqual(Set(reports(of: .suspend).map(\.syncIdentifier)).count, 1, "the halt's, no second one")

        Thread.sleep(forTimeInterval: 1)
        settle()
        XCTAssertEqual(oneFinal(of: final)?.deliveredUnits, final?.deliveredUnits, "not another once the wait is up")
    }

    func testHaltNamingNoRecordWaitsOnAcrossARestart() throws {
        let tempBasal = runTempBasalTheReservoirRunsDryOn()
        link.notify("6200520401000000000000000010")
        settle()
        XCTAssertNil(firstDosesReported())
        let saved = try XCTUnwrap(delegate.savedState)

        try restart(from: saved)
        XCTAssertEqual(pumpManager.pendingTempBasalEnd?.awaitsRecord, true, "waiting on")
        XCTAssertEqual(pumpManager.heartbeatSync(), .full)

        scriptRecordOfTheTempBasalTheReservoirRanDryOn()
        link.deliverFullStatus(Self.fullStatusAfterTheReservoirRanDry)
        settle()

        XCTAssertEqual(link.writtenCommands, [CommandType.GET_RECORD])
        XCTAssertNil(pumpManager.pendingTempBasalEnd)
        let doses = try XCTUnwrap(firstDosesReported())
        XCTAssertEqual(doses.map(\.type), [.tempBasal, .suspend])
        XCTAssertEqual(doses.first?.startDate, tempBasal.startDate)
        XCTAssertEqual(doses.first?.isMutable, false)
        XCTAssertEqual(doses.first?.deliveredUnits ?? 0, 0.25, accuracy: 0.001, "from record 1641")
    }

    func testHaltNamingNoRecordWaitsOnAcrossARestartPastAStatusNamingNone() throws {
        let tempBasal = runTempBasalTheReservoirRunsDryOn()
        link.notify("6200520401000000000000000010")
        settle()
        try restart(from: try XCTUnwrap(delegate.savedState))

        link.notify("620012040100000000000000")
        settle()
        XCTAssertEqual(link.writtenCommands, [])
        XCTAssertNil(firstDosesReported())
        XCTAssertEqual(pumpManager.pendingTempBasalEnd?.awaitsRecord, true, "neither settled nor named")

        scriptRecordOfTheTempBasalTheReservoirRanDryOn()
        link.deliverFullStatus(Self.fullStatusAfterTheReservoirRanDry)
        settle()

        let doses = try XCTUnwrap(firstDosesReported())
        XCTAssertEqual(doses.map(\.type), [.tempBasal, .suspend])
        XCTAssertEqual(doses.first?.startDate, tempBasal.startDate)
        XCTAssertEqual(doses.first?.deliveredUnits ?? 0, 0.25, accuracy: 0.001, "from record 1641")
    }

    func testHaltNamingNoRecordGoesFinalFromOurEstimateAfterARestartWithNoStatus() throws {
        let wait = MedtrumPumpManager.tempBasalEndRecordWait
        MedtrumPumpManager.tempBasalEndRecordWait = 0.5
        addTeardownBlock { MedtrumPumpManager.tempBasalEndRecordWait = wait }

        let tempBasal = runTempBasalTheReservoirRunsDryOn()
        link.notify("6200520401000000000000000010")
        settle()
        try restart(from: try XCTUnwrap(delegate.savedState))
        XCTAssertEqual(pumpManager.pendingTempBasalEnd?.awaitsRecord, true)

        XCTAssertTrue(giveTime(timeout: 5) { self.pumpManager.pendingTempBasalEnd == nil }, "given up on")
        settle()

        XCTAssertEqual(link.writtenCommands, [])
        let doses = try XCTUnwrap(firstDosesReported())
        XCTAssertEqual(doses.map(\.type), [.tempBasal, .suspend])
        XCTAssertEqual(doses.first?.startDate, tempBasal.startDate)
        XCTAssertEqual(doses.first?.isMutable, false)
        XCTAssertEqual(doses.first?.deliveredUnits ?? 0, 0.25, accuracy: 0.051, "by our estimate")
        XCTAssertNotNil(oneFinal(of: doses.first))
    }

    func testHaltNamingNoRecordIsNotNamedByAStaleStatus() throws {
        let tempBasal = runTempBasalTheReservoirRunsDryOn()
        link.notify("6200520401000000000000000010")
        settle()

        link.notify("620001" + "6806" + "1201")
        settle()
        XCTAssertEqual(pumpManager.pendingTempBasalEnd?.awaitsRecord, true, "1640 is read already")
        notify("620001" + "6b06" + "1201", receivedAgo: 5)
        XCTAssertEqual(pumpManager.pendingTempBasalEnd?.awaitsRecord, true, "received before the halt")
        XCTAssertEqual(link.writtenCommands, [])
        XCTAssertNil(firstDosesReported())

        scriptRecordOfTheTempBasalTheReservoirRanDryOn()
        link.deliverFullStatus(Self.fullStatusAfterTheReservoirRanDry)
        settle()

        XCTAssertEqual(link.writtenCommands, [CommandType.GET_RECORD])
        let doses = try XCTUnwrap(firstDosesReported())
        XCTAssertEqual(doses.map(\.type), [.tempBasal, .suspend])
        XCTAssertEqual(doses.first?.startDate, tempBasal.startDate)
        XCTAssertEqual(doses.first?.deliveredUnits ?? 0, 0.25, accuracy: 0.001, "from record 1641")
    }

    func testRecordSyncReadsNothingWhileAHaltWaitsForItsRecord() throws {
        let tempBasal = runTempBasalTheReservoirRunsDryOn()
        link.notify("6200520401000000000000000010")
        settle()
        pumpManager.state.currentSequenceNumber = 1643

        syncRecords()
        XCTAssertEqual(link.writtenCommands, [])
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 1640)
        XCTAssertEqual(pumpManager.pendingTempBasalEnd?.awaitsRecord, true)

        scriptRecordOfTheTempBasalTheReservoirRanDryOn()
        link.deliverFullStatus(Self.fullStatusAfterTheReservoirRanDry)
        settle()
        let final = finals(of: reports(of: .tempBasal).first { $0.startDate == tempBasal.startDate })
        XCTAssertEqual(final.first?.deliveredUnits ?? 0, 0.25, accuracy: 0.001, "from record 1641")
    }

    func testSuspendSegmentShownWithoutStorageNamesItsRecordBySequence() throws {
        let tempBasal = runTempBasalTheReservoirRunsDryOn()
        scriptRecordOfTheTempBasalTheReservoirRanDryOn()
        link.notify(PatchBytes.basalNotification(
            type: .SUSPEND_LOW_GLUCOSE, sequence: 1641, patchId: 274, start: Date(timeIntervalSinceReferenceDate: 814_698_540), rate: 0
        ))
        settle()

        XCTAssertEqual(link.writtenCommands, [CommandType.GET_RECORD])
        XCTAssertNil(pumpManager.pendingTempBasalEnd)
        let doses = try XCTUnwrap(firstDosesReported())
        XCTAssertEqual(doses.map(\.type), [.tempBasal, .suspend])
        XCTAssertEqual(doses.first?.startDate, tempBasal.startDate)
        XCTAssertEqual(doses.first?.deliveredUnits ?? 0, 0.25, accuracy: 0.001, "from record 1641")
    }

    func testHaltNamingNoRecordWithABolusRunningReadsBothOnceTheBolusIsOver() throws {
        let tempBasal = runTempBasalTheReservoirRunsDryOn()
        let bolusStart = Self.reservoirRanDryAt.addingTimeInterval(-60)
        link.script(
            CommandType.SET_BOLUS,
            PatchBytes.answer(
                command: CommandType.SET_BOLUS,
                body: UInt64(1641).toData(length: 2) + UInt64(274).toData(length: 2) + bolusStart.toMedtrumSeconds()
            )
        )
        XCTAssertNil(commandBolus(0.5, activationType: .automatic))
        settle()

        link.notify("6200520401000000000000000010")
        settle()
        XCTAssertEqual(pumpManager.pendingTempBasalEnd?.awaitsRecord, true)
        XCTAssertNil(pumpManager.heartbeatSync(), "not while the bolus runs")

        link.notify("620200" + "80" + "0600")
        settle()
        XCTAssertEqual(pumpManager.heartbeatSync(), .full, "the bolus over")
        XCTAssertNil(finals(of: reports(of: .bolus).first).first, "held behind the temp basal's end")

        link.script(CommandType.GET_RECORD, PatchBytes.bolusRecord(
            sequence: 1641, patchId: 274, start: bolusStart, amount: 0.5, delivered: 0.35
        ))
        link.script(CommandType.GET_RECORD, PatchBytes.basalRecord(
            sequence: 1642, patchId: 274, type: .ABSOLUTE_TEMP, start: Self.tempBasalTheReservoirRanDryOnStart,
            end: Self.reservoirRanDryAt, rate: 4.6, delivered: 0.25, endReason: .STOP_EMPTY
        ))
        link.deliverFullStatus(notification: "620001" + "6b06" + "1201", duringReconnect: false)
        settle()

        XCTAssertNil(pumpManager.pendingTempBasalEnd)
        XCTAssertEqual(link.writtenCommands, [CommandType.SET_BOLUS, CommandType.GET_RECORD, CommandType.GET_RECORD])
        let tempBasalFinal = oneFinal(of: reports(of: .tempBasal).first { $0.startDate == tempBasal.startDate })
        XCTAssertEqual(tempBasalFinal?.deliveredUnits ?? 0, 0.25, accuracy: 0.001, "from record 1642")
        let bolusFinal = oneFinal(of: reports(of: .bolus).first)
        XCTAssertEqual(bolusFinal?.deliveredUnits ?? 0, 0.35, accuracy: 0.001, "from record 1641, not its completion")
    }

    func testSecondHaltInTheStatusACommandAsksForReadsTheFirstEndBeforeEndingTheNewTempBasal() throws {
        let tempBasal = runTempBasalTheReservoirRunsDryOn()
        notify("4300520401000000000000000010", receivedAgo: 5)
        XCTAssertEqual(pumpManager.pendingTempBasalEnd?.awaitsRecord, true)

        let resumedAt = Self.reservoirRanDryAt.addingTimeInterval(-3)
        link.script(CommandType.RESUME_PUMP, PatchBytes.segmentAnswer(
            command: CommandType.RESUME_PUMP, type: .STANDARD, rate: 0.7, sequence: 1641, patchId: 274, start: resumedAt
        ))
        link.script(CommandType.SYNCHRONIZE, .timeout)
        XCTAssertNil(commandResume())
        settle()
        XCTAssertEqual(pumpManager.pendingTempBasalEnd?.awaitsRecord, true, "the status did not come")
        changeWallClock(by: -1)

        link.script(CommandType.SET_TEMP_BASAL, PatchBytes.segmentAnswer(
            command: CommandType.SET_TEMP_BASAL, type: .ABSOLUTE_TEMP, rate: 1, sequence: 1641, patchId: 274,
            start: resumedAt.addingTimeInterval(1)
        ))
        link.script(CommandType.SYNCHRONIZE, PatchBytes.answer(
            command: CommandType.SYNCHRONIZE,
            body: Data([PatchState.hourlyMaxSuspended.rawValue, 0x00, 0x01]) + UInt64(1643).toData(length: 2) + UInt64(274).toData(length: 2)
        ))
        scriptRecordOfTheTempBasalTheReservoirRanDryOn()
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(1, duration: 30 * Self.minute))
        settle()

        XCTAssertEqual(Array(link.writtenCommands.prefix(5)), [
            CommandType.RESUME_PUMP, CommandType.SYNCHRONIZE, CommandType.SET_TEMP_BASAL, CommandType.SYNCHRONIZE,
            CommandType.GET_RECORD
        ])
        let final = oneFinal(of: reports(of: .tempBasal).first { $0.startDate == tempBasal.startDate })
        XCTAssertEqual(final?.deliveredUnits ?? 0, 0.25, accuracy: 0.001, "from record 1641, not 0.24 U by our estimate")
        XCTAssertEqual(pumpManager.state.basalDose.type, .suspend)
    }

    func testBaseResetInTheStatusTheDeactivationAsksForEndsTheSessionWithNoStop() throws {
        let tempBasal = runTempBasalTheReservoirRunsDryOn()
        link.notify("6200520401000000000000000010")
        settle()

        link.script(CommandType.SYNCHRONIZE, PatchBytes.answer(
            command: CommandType.SYNCHRONIZE,
            body: Data([PatchState.none.rawValue, 0x00, 0x01]) + UInt64(1).toData(length: 2) + UInt64(999).toData(length: 2)
        ))
        let result: MedtrumDeactivatePatchResult? = completion(of: "deactivatePatch") { done in
            self.pumpManager.deactivatePatch(done)
        }
        settle()

        guard case .success? = result else {
            XCTFail("Not deactivated: \(String(describing: result))")
            return
        }
        XCTAssertEqual(link.writtenCommands, [CommandType.SYNCHRONIZE], "no stop")
        XCTAssertTrue(pumpManager.state.patchSessionEnded)
        XCTAssertNil(pumpManager.pendingTempBasalEnd)
        let final = oneFinal(of: reports(of: .tempBasal).first { $0.startDate == tempBasal.startDate })
        XCTAssertEqual(final?.deliveredUnits ?? 0, 0.25, accuracy: 0.051, "by our estimate")
    }

    private func oneFinal(of dose: DoseEntry?, file: StaticString = #filePath, line: UInt = #line) -> DoseEntry? {
        let copies = finals(of: dose)
        guard let first = copies.first else {
            XCTFail("No final", file: file, line: line)
            return nil
        }
        for copy in copies.dropFirst() {
            XCTAssertEqual(copy.deliveredUnits, first.deliveredUnits, "copies differ", file: file, line: line)
            XCTAssertEqual(copy.startDate, first.startDate, "copies differ", file: file, line: line)
            XCTAssertEqual(copy.endDate, first.endDate, "copies differ", file: file, line: line)
        }
        return first
    }

    private func deactivateThePatchTheReservoirRanDryOn() -> Bool? {
        link.script(
            CommandType.STOP_PATCH,
            PatchBytes.answer(command: CommandType.STOP_PATCH, body: UInt64(1643).toData(length: 2) + UInt64(274).toData(length: 2))
        )
        let result: MedtrumDeactivatePatchResult? = completion(of: "deactivatePatch") { done in
            self.pumpManager.deactivatePatch(done)
        }
        settle()
        guard let result else {
            return nil
        }
        if case .success = result {
            return true
        }
        return false
    }

    private func firstDosesReported() -> [DoseEntry]? {
        delegate.batches.lazy.map { $0.events.compactMap(\.dose) }.first { !$0.isEmpty }
    }

    private static let tempBasalTheReservoirRanDryOnStart = Date(timeIntervalSinceReferenceDate: 814_698_350)
    private static let reservoirRanDryAt = Date(timeIntervalSinceReferenceDate: 814_698_535)

    private static let fullStatusAfterTheReservoirRanDry = [
        "21039201000062e00f0000c7fe161864eb596b40",
        "21039202061201040100005dc104000000beed"
    ]

    @discardableResult private func runTempBasalTheReservoirRunsDryOn() -> UnfinalizedDose {
        let state = activePatchState(patchId: 274, scheduledRate: 0.7, sequence: 1640, reservoir: 0.5)
        let tempBasal = runningTempBasal(
            rate: 4.6,
            startedAgo: 185,
            duration: 30 * Self.minute,
            pumpStartTime: Self.tempBasalTheReservoirRanDryOnStart
        )
        state.basalDose = tempBasal
        state.basalState = .tempBasal
        alignPatchClock(state, patchTime: Self.reservoirRanDryAt)
        makeManager(state)
        return tempBasal
    }

    private func scriptRecordOfTheTempBasalTheReservoirRanDryOn() {
        link.script(CommandType.GET_RECORD, [
            "276393010000aa2002ff9e75aef7120169066e62",
            "27639302bd1b182cbe1b1806095c0005005c00fa",
            "27639303ab01b5162051"
        ])
    }

    private func scriptRecordsAfterTheTempBasalTheReservoirRanDryOn() {
        link.script(CommandType.GET_RECORD, [
            "2b6394010000aa240aff9e75aef712016a062c69",
            "2b639402be1b187800ffff8428c23f77c85b3f7f",
            "2b63940300000000bd1d794d9da1"
        ])
        link.script(CommandType.GET_RECORD, [
            "276395010000aa2003ff9e75aef712016b065bda",
            "27639502c104002cbe1b180800ffffa20ea20e23",
            "2763950383693d2dd13a"
        ])
    }

    // MARK: - Turned down

    func testRejectedSetWithNoCancelLeavesTheTempBasalRunning() {
        let tempBasal = runTempBasalOfOurs()
        pumpManager.state.basalState = .active

        link.script(CommandType.SET_TEMP_BASAL, .failure(.invalidResponse(code: 8)))
        guard case .communication? = commandTempBasal(0.5, duration: 30 * Self.minute) else {
            XCTFail("The set did not fail")
            return
        }
        settle()

        XCTAssertEqual(link.writtenCommands, [CommandType.SET_TEMP_BASAL])
        XCTAssertTrue(pumpManager.state.basalDose === tempBasal)
        XCTAssertFalse(tempBasal.isFinished)
        XCTAssertEqual(delegate.batches.count, 0)
    }

    func testRejectedSetAfterTheCancelEndsTheTempBasalAtTheCancel() {
        let tempBasal = runTempBasalOfOurs()
        link.script(CommandType.CANCEL_TEMP_BASAL, cancelAnswer())
        link.script(CommandType.SET_TEMP_BASAL, .failure(.invalidResponse(code: 8)))
        link.script(CommandType.GET_RECORD, recordOfOurTempBasal(delivered: 0.35))
        guard case .communication? = commandTempBasal(0.5, duration: 30 * Self.minute) else {
            XCTFail("The set did not fail")
            return
        }
        settle()

        XCTAssertEqual(delegate.batches.first?.events.map(\.dose?.type), [.tempBasal, .basal])
        let final = delegate.batches.first?.events.first?.dose
        XCTAssertEqual(final?.startDate, tempBasal.startDate)
        XCTAssertEqual(final?.deliveredUnits ?? 0, 0.35, accuracy: 0.001)
        XCTAssertEqual(pumpManager.state.basalDose.type, .basal)
        XCTAssertEqual(pumpManager.state.basalState, .active)
    }

    /// After such a rejection a status shows the temp basal running: the next set cancels it first, and goes through
    func testSetAfterARejectedOneCancelsTheTempBasalAStatusShows() {
        runTempBasalOfOurs()
        pumpManager.state.basalState = .active
        link.script(CommandType.SET_TEMP_BASAL, .failure(.invalidResponse(code: 8)))
        XCTAssertNotNil(commandTempBasal(0.5, duration: 30 * Self.minute))

        link.notify(PatchBytes.basalNotification(type: .ABSOLUTE_TEMP, sequence: 130, patchId: 251, start: Self.ourStart, rate: 1.2))
        settle()
        XCTAssertEqual(pumpManager.state.basalState, .tempBasal)

        scriptCancelAndSet()
        link.script(CommandType.GET_RECORD, recordOfOurTempBasal(delivered: 0.35))
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        XCTAssertEqual(
            Array(link.writtenCommands.prefix(3)),
            [CommandType.SET_TEMP_BASAL, CommandType.CANCEL_TEMP_BASAL, CommandType.SET_TEMP_BASAL]
        )
        XCTAssertEqual(pumpManager.state.basalDose.value, 0.5, accuracy: 0.001)
    }

    /// A full status the patch answered before the set, taken after it: the schedule it shows began before the temp basal.
    /// It does not end it, so the next set still cancels first.
    func testFullStatusFromBeforeTheSetLeavesTheTempBasalRunning() {
        makeManager(activePatchState(patchId: 251, scheduledRate: 0.7, sequence: 131, reservoir: 150))
        link.script(CommandType.SET_TEMP_BASAL, setAnswer())
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()
        let tempBasal = pumpManager.state.basalDose

        link.deliverFullStatus(notification: scheduledBasalRunning(), duringReconnect: false)
        settle()

        XCTAssertEqual(pumpManager.state.basalState, .tempBasal)
        XCTAssertTrue(pumpManager.state.basalDose === tempBasal)
        XCTAssertFalse(tempBasal.isFinished)
    }
}
