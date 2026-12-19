import LoopKit
@testable import MedtrumKit
import XCTest

// MARK: - Killed while a temp basal's records are read as it ends

extension ManagerTempBasalScenarioTests {
    func testTempBasalASuspendEndedIsReadAfterARestartDuringItsRead() throws {
        let tempBasal = try suspendCommandKilledDuringTheRead().tempBasal
        XCTAssertNotNil(pumpManager.pendingTempBasalEnd, "waiting on its read again")

        pumpManager.resendUnacknowledgedFinalsIfDue()
        settle()
        XCTAssertTrue(delegate.batches.isEmpty)

        link.script(CommandType.GET_RECORD, recordOfOurTempBasal(delivered: 0.35, endReason: .SUSPEND_MANUAL))
        link.deliverFullStatus(notification: haltNotification(.suspended, at: Self.ourEnd, newestRecord: 131), duringReconnect: true)
        settle()

        XCTAssertEqual(link.writtenCommands.last, CommandType.GET_RECORD)
        XCTAssertNil(pumpManager.pendingTempBasalEnd)
        XCTAssertEqual(delegate.batches.count, 1)
        let doses = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
        XCTAssertEqual(doses.map(\.type), [.tempBasal, .suspend])
        XCTAssertEqual(doses.first?.startDate, tempBasal.startDate)
        XCTAssertEqual(doses.first?.isMutable, false)
        XCTAssertEqual(doses.first?.deliveredUnits ?? 0, 0.35, accuracy: 0.001, "from its record, not 0.4 U by our estimate")
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 131)
        XCTAssertTrue(pumpManager.state.heldBasalDoses.isEmpty, "stored")
        assertOneFinal(of: doses.first)

        link.script(CommandType.RESUME_PUMP, PatchBytes.segmentAnswer(
            command: CommandType.RESUME_PUMP, type: .STANDARD, rate: 0.7, sequence: 131, patchId: 251, start: Self.ourEnd.addingTimeInterval(60)
        ))
        advanceClock(by: 60)
        XCTAssertNil(commandResume())
        settle()
        XCTAssertEqual(reports(of: .resume).count, 1)
        XCTAssertEqual(reports(of: .suspend).count, 1)
    }

    func testTempBasalASuspendEndedFallsBackToOurEstimateWhenItsReadAfterTheRestartFails() throws {
        let tempBasal = try suspendCommandKilledDuringTheRead().tempBasal

        link.script(CommandType.GET_RECORD, .timeout)
        link.deliverFullStatus(notification: haltNotification(.suspended, at: Self.ourEnd, newestRecord: 131), duringReconnect: true)
        settle()

        let doses = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
        XCTAssertEqual(doses.map(\.type), [.tempBasal, .suspend])
        XCTAssertEqual(doses.first?.startDate, tempBasal.startDate)
        XCTAssertEqual(doses.first?.isMutable, false)
        XCTAssertEqual(doses.first?.deliveredUnits ?? 0, 0.4, accuracy: 0.001, "1.2 U/h for 20 min, by our estimate")
        XCTAssertNil(pumpManager.pendingTempBasalEnd)
    }

    func testTempBasalASuspendEndedGoesFinalFromOurEstimateWithNoLinkAfterTheRestart() throws {
        let tempBasal = try suspendCommandKilledDuringTheRead().tempBasal
        let written = link.writtenCommands.count

        advanceClock(by: MedtrumPumpManager.tempBasalEndFromLastRunLinkWait - 5)
        pumpManager.resendUnacknowledgedFinalsIfDue()
        settle()
        XCTAssertTrue(delegate.batches.isEmpty, "not yet")

        advanceClock(by: 5)
        pumpManager.resendUnacknowledgedFinalsIfDue()
        settle()

        XCTAssertEqual(link.writtenCommands.count, written, "no link")
        let doses = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
        XCTAssertEqual(doses.map(\.type), [.tempBasal, .suspend])
        XCTAssertEqual(doses.first?.startDate, tempBasal.startDate)
        XCTAssertEqual(doses.first?.deliveredUnits ?? 0, 0.4, accuracy: 0.001, "by our estimate")
        XCTAssertTrue(pumpManager.state.heldBasalDoses.isEmpty)

        link.notify(haltNotification(.suspended, at: Self.ourEnd, newestRecord: 131))
        settle()
        XCTAssertEqual(link.writtenCommands.count, written, "nothing read")
        assertOneFinal(of: doses.first)
    }

    func testTempBasalSavedWaitingOnItsRecordByTheBuildBeforeGoesFinalFromOurEstimate() throws {
        var raw = try suspendCommandKilledDuringTheRead(restarting: false).saved
        let awaiting = try XCTUnwrap(raw["awaitingRecord"] as? [UnfinalizedDose.RawValue])
        XCTAssertTrue(awaiting.contains { $0["endReadLastRecord"] as? Int == 131 }, "kept with it")
        raw["awaitingRecord"] = awaiting.map { dose in
            var dose = dose
            dose["endReadLastRecord"] = nil
            dose["endReadPatchEnd"] = nil
            return dose
        }
        try restart(from: raw)
        let written = link.writtenCommands.count
        let ended = try XCTUnwrap(pumpManager.state.awaitingRecord.first { $0.type == .tempBasal })
        XCTAssertTrue(ended.isFinished)
        XCTAssertNil(ended.snapshot.endReadLastRecord)
        XCTAssertNil(pumpManager.pendingTempBasalEnd)

        pumpManager.resendUnacknowledgedFinalsIfDue()
        settle()

        XCTAssertEqual(link.writtenCommands.count, written)
        let doses = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
        XCTAssertEqual(doses.map(\.type), [.tempBasal, .suspend])
        XCTAssertEqual(doses.first?.deliveredUnits ?? 0, 0.4, accuracy: 0.001, "by our estimate")
    }

    func testTempBasalACancelEndedIsReadAfterARestartDuringItsRead() throws {
        let tempBasal = runTempBasalOfOurs()
        scriptCancel()
        let duringRead = Locked<PumpManager.RawStateValue?>(nil)
        link.script(CommandType.GET_RECORD, .fragments(recordOfOurTempBasal(delivered: 0.35))) { [unowned self] in
            duringRead.value = delegate.savedState
        }
        XCTAssertNil(commandTempBasal(0, duration: 0))
        settle()

        try restart(from: duringRead.value)
        XCTAssertEqual(pumpManager.state.basalDose.type, .basal)
        XCTAssertNotNil(pumpManager.pendingTempBasalEnd)

        link.script(CommandType.GET_RECORD, recordOfOurTempBasal(delivered: 0.35))
        link.deliverFullStatus(notification: scheduledBasalRunning(), duringReconnect: true)
        settle()

        let doses = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
        XCTAssertEqual(doses.map(\.type), [.tempBasal, .basal])
        XCTAssertEqual(doses.first?.startDate, tempBasal.startDate)
        XCTAssertEqual(doses.first?.isMutable, false)
        XCTAssertEqual(doses.first?.deliveredUnits ?? 0, 0.35, accuracy: 0.001, "from its record")
        XCTAssertTrue(pumpManager.state.heldBasalDoses.isEmpty)
    }

    // MARK: Records left to the sync

    func testRecordsATempBasalsReadLeftToTheSyncAreReadByTheNextHeartbeat() {
        runTempBasalOfOurs()
        link.script(CommandType.GET_RECORD, recordOfOurTempBasal(delivered: 0.35, endReason: .STOP_OCCLUSION))
        link.notify(haltNotification(.occlusion, at: nil, newestRecord: 133))
        settle()
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 131)

        pumpManager.state.lastSync = Date.now
        XCTAssertEqual(pumpManager.heartbeatSync(), .records, "no dose waits on them, the status fresh")
        link.script(CommandType.GET_RECORD, PatchBytes.otherRecord(type: 3, sequence: 132, patchId: 251))
        link.script(CommandType.GET_RECORD, PatchBytes.otherRecord(type: 3, sequence: 133, patchId: 251))
        syncRecords(.awaitingDoses)

        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 133)
        XCTAssertNil(pumpManager.heartbeatSync(), "read up")
    }

    func testRecordsACommandToldOfAreLeftToTheBolusBehindItForAMoment() {
        startOnTheSchedule()
        pumpManager.openTempBasalEndReadDelay = 60
        setTempBasalOnTheSchedule()
        XCTAssertEqual(pumpManager.state.currentSequenceNumber, 515)
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 513)

        pumpManager.state.lastSync = Date.now
        XCTAssertNil(pumpManager.heartbeatSync(), "right after the command")
        advanceClock(by: 60)
        XCTAssertEqual(pumpManager.heartbeatSync(), .records)
    }

    func testTempBasalEndReadSurvivesTheRoundTrip() throws {
        let dose = runningTempBasal(rate: 1.2, startedAgo: 20 * Self.minute, duration: 30 * Self.minute, pumpStartTime: Self.ourStart)
        dose.finish(.cancelled, endedAt: Date.now)
        dose.noteEndRead(lastRecord: 131, patchEnd: Self.ourEnd)

        let restored = try XCTUnwrap(UnfinalizedDose(rawValue: dose.rawValue))
        XCTAssertEqual(restored.snapshot.endReadLastRecord, 131)
        XCTAssertEqual(restored.snapshot.endReadPatchEnd, Self.ourEnd)

        var raw = dose.rawValue
        raw["endReadLastRecord"] = nil
        raw["endReadPatchEnd"] = nil
        let old = try XCTUnwrap(UnfinalizedDose(rawValue: raw))
        XCTAssertNil(old.snapshot.endReadLastRecord)
        XCTAssertNil(old.snapshot.endReadPatchEnd)
        XCTAssertTrue(old.isFinished)
    }

    func testTempBasalASuspendEndedGoesFinalFromOurEstimateAtTheBoundWithNoLoopRun() throws {
        let delay = MedtrumPumpManager.tempBasalEndFromLastRunCheckDelay
        MedtrumPumpManager.tempBasalEndFromLastRunCheckDelay = 0.5
        addTeardownBlock { MedtrumPumpManager.tempBasalEndFromLastRunCheckDelay = delay }

        let tempBasal = try suspendCommandKilledDuringTheRead().tempBasal
        let written = link.writtenCommands.count
        XCTAssertNotNil(pumpManager.pendingTempBasalEnd, "not yet")

        XCTAssertTrue(giveTime(timeout: 5) { self.pumpManager.pendingTempBasalEnd == nil }, "given up on, no loop run")
        settle()

        XCTAssertEqual(link.writtenCommands.count, written, "no link")
        let doses = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
        XCTAssertEqual(doses.map(\.type), [.tempBasal, .suspend])
        XCTAssertEqual(doses.first?.startDate, tempBasal.startDate)
        XCTAssertEqual(doses.first?.isMutable, false)
        XCTAssertEqual(doses.first?.deliveredUnits ?? 0, 0.4, accuracy: 0.001, "by our estimate")
        XCTAssertTrue(pumpManager.state.heldBasalDoses.isEmpty)
    }

    func testTempBasalASuspendEndedIsNotRestoredAgainOnceItEndedTheBoundAgo() throws {
        let killed = try suspendCommandKilledDuringTheRead()
        XCTAssertNotNil(pumpManager.pendingTempBasalEnd, "waiting on its read")

        var raw = pumpManager.rawState
        let awaiting = try XCTUnwrap(raw["awaitingRecord"] as? [UnfinalizedDose.RawValue])
        raw["awaitingRecord"] = awaiting.map { dose in
            var dose = dose
            if let finishedAt = dose["finishedAt"] as? Date {
                dose["finishedAt"] = finishedAt.addingTimeInterval(-MedtrumPumpManager.tempBasalEndFromLastRunLinkWait)
            }
            return dose
        }
        try restart(from: raw)
        XCTAssertNil(pumpManager.pendingTempBasalEnd, "not waited on again")
        let written = link.writtenCommands.count

        pumpManager.resendUnacknowledgedFinalsIfDue()
        settle()

        XCTAssertEqual(link.writtenCommands.count, written)
        let doses = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
        XCTAssertEqual(doses.map(\.type), [.tempBasal, .suspend])
        XCTAssertEqual(doses.first?.startDate, killed.tempBasal.startDate)
        XCTAssertEqual(doses.first?.isMutable, false)
        XCTAssertEqual(doses.first?.deliveredUnits ?? 0, 0.4, accuracy: 0.001, "by our estimate")
    }

    func testTempBasalRestoredWaitingOnItsReadHoldsBehindItOnlyWhatFollowedIt() throws {
        checksLoopOrdering = false
        let killed = try suspendCommandKilledDuringTheRead(restarting: false)
        let start = killed.tempBasal.startDate
        hostSuspendedSince = start.addingTimeInterval(-Self.minute)
        var kept = UnfinalizedDose(resumeStartTime: start, insulinType: nil).rawValue
        kept["heldAt"] = start
        var raw = killed.saved
        raw["heldBasalDoses"] = [kept] + (raw["heldBasalDoses"] as? [UnfinalizedDose.RawValue] ?? [])
        let recordEnd = Self.ourEnd.addingTimeInterval(Self.minute)
        let awaiting = try XCTUnwrap(raw["awaitingRecord"] as? [UnfinalizedDose.RawValue])
        raw["awaitingRecord"] = awaiting.map { dose in
            var dose = dose
            if dose["endReadLastRecord"] != nil {
                dose["endReadPatchEnd"] = recordEnd
            }
            return dose
        }
        try restart(from: raw)
        XCTAssertEqual(pumpManager.state.heldBasalDoses.map(\.dose.type), [.resume, .suspend])
        XCTAssertNotNil(pumpManager.pendingTempBasalEnd)

        link.script(CommandType.GET_RECORD, PatchBytes.basalRecord(
            sequence: 131,
            patchId: 251,
            type: .ABSOLUTE_TEMP,
            start: Self.ourStart,
            end: recordEnd,
            rate: 1.2,
            delivered: 0.35,
            endReason: .SUSPEND_MANUAL
        ))
        link.deliverFullStatus(notification: haltNotification(.suspended, at: Self.ourEnd, newestRecord: 131), duringReconnect: true)
        settle()

        let doses = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
        XCTAssertEqual(doses.map(\.type), [.resume, .tempBasal, .suspend], "the resume ahead, as kept from before")
        let final = try XCTUnwrap(doses.first { $0.type == .tempBasal })
        let suspend = try XCTUnwrap(doses.first { $0.type == .suspend })
        XCTAssertEqual(final.isMutable, false)
        XCTAssertEqual(final.deliveredUnits ?? 0, 0.35, accuracy: 0.001, "from its record")
        XCTAssertEqual(final.endDate, suspend.startDate, "where the suspend starts, not at its own start")
    }

    func testTempBasalRestoredWaitingOnItsReadIsReadByABolusThatComesFirst() throws {
        let tempBasal = runTempBasalOfOurs()
        scriptCancel()
        let duringRead = Locked<PumpManager.RawStateValue?>(nil)
        link.script(CommandType.GET_RECORD, .fragments(recordOfOurTempBasal(delivered: 0.35))) { [unowned self] in
            duringRead.value = delegate.savedState
        }
        XCTAssertNil(commandTempBasal(0, duration: 0))
        settle()
        try restart(from: duringRead.value)
        XCTAssertNotNil(pumpManager.pendingTempBasalEnd)
        let written = link.writtenCommands.count

        let queueFree = DispatchSemaphore(value: 0)
        pumpManager.tempBasalEndQueue.async { queueFree.wait() }
        link.deliverFullStatus(notification: scheduledBasalRunning(), duringReconnect: true)
        delegate.queue.sync {}
        XCTAssertTrue(delegate.batches.isEmpty, "the read left to the queue")

        link.script(CommandType.GET_RECORD, recordOfOurTempBasal(delivered: 0.35))
        link.script(CommandType.SET_BOLUS, fragments: "0f13280000007b00ec009786a8178900")
        XCTAssertNil(commandBolus(1.0))
        queueFree.signal()
        settle()

        XCTAssertEqual(Array(link.writtenCommands.dropFirst(written)), [CommandType.GET_RECORD, CommandType.SET_BOLUS], "read first")
        XCTAssertNil(pumpManager.pendingTempBasalEnd)
        let doses = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
        XCTAssertEqual(doses.map(\.type), [.tempBasal, .basal])
        XCTAssertEqual(doses.first?.startDate, tempBasal.startDate)
        XCTAssertEqual(doses.first?.isMutable, false)
        XCTAssertEqual(doses.first?.deliveredUnits ?? 0, 0.35, accuracy: 0.001, "from its record, not 0.4 U by our estimate")
        XCTAssertTrue(finals(of: doses.first).allSatisfy { abs(($0.deliveredUnits ?? 0) - 0.35) < 0.001 }, "one final, the same every time")
        XCTAssertEqual(reports(of: .bolus).count, 1)
    }

    @discardableResult private func suspendCommandKilledDuringTheRead(
        restarting: Bool = true
    ) throws -> (tempBasal: UnfinalizedDose, saved: PumpManager.RawStateValue) {
        let tempBasal = runTempBasalOfOurs()
        let delivered = notifySoonAfterTheSuspend(haltNotification(.suspended, at: Self.ourEnd, newestRecord: 131))
        let duringRead = Locked<PumpManager.RawStateValue?>(nil)
        link.script(CommandType.GET_RECORD, .fragments(recordOfOurTempBasal(delivered: 0.35, endReason: .SUSPEND_MANUAL))) {
            [unowned self] in
            duringRead.value = delegate.savedState
        }
        XCTAssertNil(commandSuspend())
        wait(for: [delivered], timeout: 5)
        settle()
        XCTAssertEqual(link.writtenCommands, [CommandType.SUSPEND_PUMP, CommandType.GET_RECORD])

        let saved = try XCTUnwrap(duringRead.value, "no state handed over before the read")
        guard restarting else {
            return (tempBasal, saved)
        }
        try restart(from: saved)
        XCTAssertEqual(pumpManager.state.basalDose.type, .suspend)
        XCTAssertEqual(pumpManager.state.heldBasalDoses.map(\.dose.type), [.suspend])
        XCTAssertTrue(delegate.batches.isEmpty)
        return (tempBasal, saved)
    }
}
