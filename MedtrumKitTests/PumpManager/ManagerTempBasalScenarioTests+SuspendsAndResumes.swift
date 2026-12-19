import LoopKit
@testable import MedtrumKit
import XCTest

// MARK: - Suspends and resumes kept until the host stores them

extension ManagerTempBasalScenarioTests {
    func testSuspendCommandTheHostDidNotStoreGoesOutAgainAfterARestart() throws {
        startOnTheSchedule()
        delegate.batchReply = .fail(NSError(domain: "host", code: 1))
        link.script(CommandType.SUSPEND_PUMP, fragments: "071c050000001800")
        XCTAssertNil(commandSuspend())
        settle()
        let suspend = try XCTUnwrap(reports(of: .suspend).first)
        XCTAssertEqual(pumpManager.state.heldBasalDoses.map(\.dose.type), [.suspend], "kept: the host did not store it")

        try restart(from: delegate.savedState)
        link.script(CommandType.RESUME_PUMP, fragments: "121d06000000010c000302ed004196ac17c000")
        XCTAssertNil(commandResume())
        settle()

        assertReportedAgain(suspend, aheadOf: .resume)
        XCTAssertTrue(pumpManager.state.heldBasalDoses.isEmpty, "stored")
    }

    func testHaltTheHostDidNotStoreGoesOutAgainAfterARestart() throws {
        startOnTheSchedule()
        delegate.batchReply = .fail(NSError(domain: "host", code: 1))
        link.notify(PatchBytes.suspendNotification(suspendedAt: Self.patchTime(397_186_623)))
        settle()
        let suspend = try XCTUnwrap(reports(of: .suspend).first)

        try restart(from: delegate.savedState)
        link.notify(PatchBytes.basalNotification(type: .STANDARD, sequence: 513, patchId: 237, start: Self.patchTime(397_186_683), rate: 0.6))
        settle()

        assertReportedAgain(suspend, aheadOf: .resume)
    }

    func testResumeCommandTheHostDidNotStoreGoesOutAgainAfterARestart() throws {
        startSuspendedAMinuteAgo()
        delegate.batchReply = .fail(NSError(domain: "host", code: 1))
        link.script(CommandType.RESUME_PUMP, fragments: "121d06000000010c000302ed004196ac17c000")
        XCTAssertNil(commandResume())
        settle()
        let resume = try XCTUnwrap(reports(of: .resume).first)

        try restart(from: delegate.savedState)
        setTempBasalOnTheSchedule()

        assertReportedAgain(resume, aheadOf: .tempBasal)
    }

    func testResumeShownTheHostDidNotStoreGoesOutAgainAfterARestart() throws {
        startSuspendedAMinuteAgo()
        delegate.batchReply = .fail(NSError(domain: "host", code: 1))
        link.notify(PatchBytes.basalNotification(type: .STANDARD, sequence: 513, patchId: 237, start: Self.patchTime(397_186_620), rate: 0.6))
        settle()
        let resume = try XCTUnwrap(reports(of: .resume).first)

        try restart(from: delegate.savedState)
        setTempBasalOnTheSchedule()

        assertReportedAgain(resume, aheadOf: .tempBasal)
    }

    func testSuspendTheHostDidNotStoreGoesOutWithTheNextBatch() throws {
        startOnTheSchedule()
        delegate.batchReply = .fail(NSError(domain: "host", code: 1))
        link.script(CommandType.SUSPEND_PUMP, fragments: "071c050000001800")
        XCTAssertNil(commandSuspend())
        settle()
        let suspend = try XCTUnwrap(reports(of: .suspend).first)
        XCTAssertEqual(delegate.batches.map(\.stored), [false])

        delegate.batchReply = .acknowledge
        link.script(CommandType.RESUME_PUMP, fragments: "121d06000000010c000302ed004196ac17c000")
        XCTAssertNil(commandResume())
        settle()

        let carried = try XCTUnwrap(delegate.batches.last?.events.compactMap(\.dose))
        XCTAssertEqual(carried.filter { $0.type == .suspend || $0.type == .resume }.map(\.type), [.suspend, .resume])
        XCTAssertEqual(carried.first { $0.type == .suspend }?.syncIdentifier, suspend.syncIdentifier)
        XCTAssertTrue(pumpManager.state.heldBasalDoses.isEmpty)
        XCTAssertNil(delegate.savedState?["heldBasalDoses"])
    }

    func testSuspendAndResumeTheHostDidNotStoreGoOutAgainAfterARestartWithNoLink() throws {
        startOnTheSchedule()
        delegate.batchReply = .fail(NSError(domain: "host", code: 1))
        link.script(CommandType.SUSPEND_PUMP, fragments: "071c050000001800")
        XCTAssertNil(commandSuspend())
        link.script(CommandType.RESUME_PUMP, fragments: "121d06000000010c000302ed004196ac17c000")
        XCTAssertNil(commandResume())
        settle()
        let kept = try [XCTUnwrap(reports(of: .suspend).first), XCTUnwrap(reports(of: .resume).first)]
        let written = link.writtenCommands.count

        try restart(from: delegate.savedState)
        pumpManager.resendUnacknowledgedFinalsIfDue()
        settle()

        XCTAssertEqual(link.writtenCommands.count, written, "no link")
        let doses = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
        XCTAssertEqual(doses.map(\.syncIdentifier), kept.map(\.syncIdentifier), "again, in order")
        XCTAssertTrue(pumpManager.state.heldBasalDoses.isEmpty, "stored")

        pumpManager.resendUnacknowledgedFinalsIfDue()
        settle()
        XCTAssertEqual(delegate.batches.count, 1, "nothing left to send")
    }

    // MARK: The temp basal a suspend command ends

    func testSuspendCommandWaitsForItsStatusAndReadsTheTempBasalsRecord() throws {
        let tempBasal = runTempBasalOfOurs()
        let delivered = notifySoonAfterTheSuspend(haltNotification(.suspended, at: Self.ourEnd, newestRecord: 131))
        link.script(CommandType.GET_RECORD, recordOfOurTempBasal(delivered: 0.35, endReason: .SUSPEND_MANUAL))
        XCTAssertNil(commandSuspend())
        wait(for: [delivered], timeout: 5)
        settle()

        XCTAssertEqual(link.writtenCommands, [CommandType.SUSPEND_PUMP, CommandType.GET_RECORD])
        let final = try XCTUnwrap(reports(of: .tempBasal).first { $0.startDate == tempBasal.startDate && !$0.isMutable })
        XCTAssertEqual(final.deliveredUnits ?? 0, 0.35, accuracy: 0.001, "from its record")
        XCTAssertEqual(reports(of: .suspend).count, 1)
        XCTAssertEqual(pumpManager.state.basalDose.type, .suspend)
    }

    func testSuspendCommandReadsUpToTheRecordAHeartbeatNamesAfterIt() throws {
        let tempBasal = runTempBasalOfOurs()
        let delivered = notifySoonAfterTheSuspend(Self.heartbeat(naming: 131))
        link.script(CommandType.GET_RECORD, recordOfOurTempBasal(delivered: 0.35, endReason: .SUSPEND_MANUAL))
        XCTAssertNil(commandSuspend())
        wait(for: [delivered], timeout: 5)
        settle()

        XCTAssertEqual(link.writtenCommands, [CommandType.SUSPEND_PUMP, CommandType.GET_RECORD])
        let final = try XCTUnwrap(reports(of: .tempBasal).first { $0.startDate == tempBasal.startDate && !$0.isMutable })
        XCTAssertEqual(final.deliveredUnits ?? 0, 0.35, accuracy: 0.001, "from its record")
    }

    func testSuspendCommandWithTheTempBasalsRecordUnreadableFinalizesItFromOurEstimate() throws {
        let tempBasal = runTempBasalOfOurs()
        let delivered = notifySoonAfterTheSuspend(Self.heartbeat(naming: 131))
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandSuspend())
        wait(for: [delivered], timeout: 5)
        settle()

        XCTAssertEqual(link.writtenCommands, [CommandType.SUSPEND_PUMP, CommandType.GET_RECORD])
        let final = try XCTUnwrap(reports(of: .tempBasal).first { $0.startDate == tempBasal.startDate && !$0.isMutable })
        XCTAssertEqual(final.deliveredUnits ?? 0, 0.4, accuracy: 0.001, "1.2 U/h for 20 min, by our estimate")
    }

    func testSuspendCommandWithNothingAnnouncedIsDatedAtItsAnswer() throws {
        let tempBasal = runTempBasalOfOurs()
        link.script(CommandType.SUSPEND_PUMP, fragments: "071c050000001800")
        let sentAt = Date.now
        XCTAssertNil(commandSuspend())
        XCTAssertGreaterThanOrEqual(Date.now.timeIntervalSince(sentAt), MedtrumPumpManager.suspendAnnouncementWait, "waited")
        settle()

        let suspend = try XCTUnwrap(reports(of: .suspend).first)
        XCTAssertLessThan(suspend.startDate.timeIntervalSince(sentAt), 1, "at the answer")
        let final = try XCTUnwrap(reports(of: .tempBasal).first { $0.startDate == tempBasal.startDate && !$0.isMutable })
        XCTAssertEqual(final.endDate, suspend.startDate)
    }

    func testSuspendCommandWithNothingAnnouncedReadsTheRecordsUnreadBeforeIt() throws {
        let tempBasal = runTempBasalOfOurs()
        pumpManager.state.currentSequenceNumber = 131
        link.script(CommandType.SUSPEND_PUMP, fragments: "071c050000001800")
        link.script(CommandType.GET_RECORD, PatchBytes.basalRecord(
            sequence: 131, patchId: 251, type: .ABSOLUTE_TEMP, start: Self.ourStart, end: Self.ourEnd.addingTimeInterval(-5 * Self.minute),
            rate: 1.2, delivered: 0.3, endReason: .SUSPEND_LOW_GLUCOSE
        ))
        XCTAssertNil(commandSuspend())
        settle()

        XCTAssertEqual(link.writtenCommands, [CommandType.SUSPEND_PUMP, CommandType.GET_RECORD])
        let final = try XCTUnwrap(reports(of: .tempBasal).first { $0.startDate == tempBasal.startDate && !$0.isMutable })
        XCTAssertEqual(final.deliveredUnits ?? 0, 0.3, accuracy: 0.001, "from its record, not 0.4 U by our estimate")
    }

    func testSuspendCommandAfterATempBasalRanItsCourseReadsItsRecordWithoutWaiting() throws {
        let state = activePatchState(patchId: 251, scheduledRate: 0.7, sequence: 130, reservoir: 150)
        let tempBasal = runningTempBasal(rate: 1.2, startedAgo: 40 * Self.minute, duration: 30 * Self.minute, pumpStartTime: Self.ourStart)
        state.basalDose = tempBasal
        state.basalState = .tempBasal
        state.currentSequenceNumber = 131
        alignPatchClock(state, patchTime: Self.ourStart.addingTimeInterval(40 * Self.minute))
        makeManager(state)
        link.script(CommandType.SUSPEND_PUMP, fragments: "071c050000001800")
        link.script(CommandType.GET_RECORD, PatchBytes.basalRecord(
            sequence: 131, patchId: 251, type: .ABSOLUTE_TEMP, start: Self.ourStart, end: Self.ourStart.addingTimeInterval(30 * Self.minute),
            rate: 1.2, delivered: 0.55, endReason: .SUCCESS
        ))

        let sentAt = Date.now
        XCTAssertNil(commandSuspend())
        XCTAssertLessThan(Date.now.timeIntervalSince(sentAt), MedtrumPumpManager.suspendAnnouncementWait, "not waited")
        settle()

        XCTAssertEqual(link.writtenCommands, [CommandType.SUSPEND_PUMP, CommandType.GET_RECORD])
        let final = try XCTUnwrap(reports(of: .tempBasal).first { $0.startDate == tempBasal.startDate && !$0.isMutable })
        XCTAssertEqual(final.deliveredUnits ?? 0, 0.55, accuracy: 0.001, "from its record, not 0.6 U by our estimate")
    }

    // MARK: After a resume dated ahead

    func testHaltInTheSecondOfAResumeDatedAheadIsDatedJustAfterIt() throws {
        let resume = try resumeDatedAhead()
        link.notify(PatchBytes.suspendNotification(suspendedAt: Self.patchTime(397_186_623)))
        settle()

        let halt = try XCTUnwrap(reports(of: .suspend).last)
        XCTAssertGreaterThan(halt.startDate, resume.startDate)
        XCTAssertEqual(LoopOrderingChecker.stored(halt.startDate), LoopOrderingChecker.stored(resume.startDate), "in its second")
    }

    func testSuspendCommandInTheSecondOfAResumeDatedAheadIsDatedAfterIt() throws {
        let resume = try resumeDatedAhead()
        link.script(CommandType.SUSPEND_PUMP, fragments: "071c050000001800")
        XCTAssertNil(commandSuspend())
        settle()

        let suspend = try XCTUnwrap(reports(of: .suspend).last)
        XCTAssertGreaterThan(suspend.startDate, resume.startDate)
    }

    func testTempBasalSetInTheSecondOfAResumeDatedAheadStartsAfterIt() throws {
        let resume = try resumeDatedAhead()
        link.script(CommandType.SET_TEMP_BASAL, PatchBytes.segmentAnswer(
            command: CommandType.SET_TEMP_BASAL, type: .ABSOLUTE_TEMP, rate: 1.2, sequence: 513, patchId: 237, start: Self.patchTime(397_186_623)
        ))
        XCTAssertNil(commandTempBasal(1.2, duration: 30 * Self.minute))
        settle()

        let tempBasal = try XCTUnwrap(reports(of: .tempBasal).first)
        XCTAssertGreaterThan(tempBasal.startDate, resume.startDate)
    }

    // MARK: The unanswered one shown late

    func testUnansweredTempBasalShownAfterTheResumeOfAReportedSuspendIsLate() throws {
        startUnansweredTempBasal()
        advanceClock(by: 302)
        notifyOnTheManagersClock(Self.halted(at: Self.c1, newestRecord: 119))
        settle()
        XCTAssertEqual(pumpManager.state.unconfirmedTempBasal?.snapshot.laterSegmentStart, Self.c1)

        advanceClock(by: 2)
        link.script(CommandType.RESUME_PUMP, PatchBytes.answer(command: CommandType.RESUME_PUMP, body: Data()))
        XCTAssertNil(commandResume())
        settle()
        XCTAssertEqual(pumpManager.state.basalDose.type, .resume)
        let batches = delegate.batches.count

        notifyOnTheManagersClock(PatchBytes.basalNotification(
            type: .ABSOLUTE_TEMP, sequence: 119, patchId: 251, start: Self.patchTime(399_933_337), rate: 0
        ))
        settle()

        XCTAssertEqual(pumpManager.state.basalDose.type, .resume)
        XCTAssertNotNil(pumpManager.state.unconfirmedTempBasal, "kept, its record to settle it")
        XCTAssertEqual(delegate.batches.count, batches, "nothing reported")
        XCTAssertFalse(reports(of: .tempBasal).contains { $0.unitsPerHour < 0.01 })
    }

    func testUnansweredTempBasalShownLateWithNoRecordOfItsIsWarnedOf() throws {
        startUnansweredTempBasal()
        advanceClock(by: 302)
        notifyOnTheManagersClock(Self.halted(at: Self.c1, newestRecord: 119))
        settle()
        notifyOnTheManagersClock(PatchBytes.basalNotification(
            type: .ABSOLUTE_TEMP, sequence: 119, patchId: 251, start: Self.patchTime(399_933_337), rate: 0
        ))
        settle()
        XCTAssertEqual(pumpManager.state.unconfirmedTempBasal?.snapshot.shownRunningFrom, Self.patchTime(399_933_337))

        advanceClock(by: 2)
        notifyOnTheManagersClock(Self.halted(at: Self.c1, newestRecord: 120))
        link.script(CommandType.GET_RECORD, Self.secondOfSchedule(120, at: Self.c1))
        syncRecords()
        XCTAssertNotNil(pumpManager.state.unconfirmedTempBasal)
        XCTAssertEqual(uncertainDeliveryErrors, 0)

        advanceClock(by: 16 * Self.minute)
        confirmRecordSequence()
        syncRecords()

        XCTAssertNil(pumpManager.state.unconfirmedTempBasal)
        XCTAssertEqual(uncertainDeliveryErrors, 1)
        XCTAssertTrue(uncertain.contains { $0.kind == .tempBasal && $0.phase == .settled(.notCounted) })
        XCTAssertFalse(reports(of: .tempBasal).contains { $0.unitsPerHour < 0.01 })
    }

    // MARK: Driving

    func startOnTheSchedule() {
        let state = activePatchState(patchId: 237, scheduledRate: 0.6, sequence: 513, reservoir: 143.95)
        alignPatchClock(state, patchTime: Self.patchTime(397_186_623))
        makeManager(state)
    }

    func setTempBasalOnTheSchedule() {
        link.script(CommandType.SET_TEMP_BASAL, PatchBytes.segmentAnswer(
            command: CommandType.SET_TEMP_BASAL, type: .ABSOLUTE_TEMP, rate: 1.2, sequence: 515, patchId: 237, start: Self.patchTime(397_186_630)
        ))
        XCTAssertNil(commandTempBasal(1.2, duration: 30 * Self.minute))
        settle()
    }

    private func assertReportedAgain(_ dose: DoseEntry, aheadOf later: DoseType, file: StaticString = #filePath, line: UInt = #line) {
        guard let batch = delegate.batches.first(where: { $0.events.contains { $0.dose?.type == later } }) else {
            XCTFail("no batch carries a \(later)", file: file, line: line)
            return
        }
        let doses = batch.events.compactMap(\.dose)
        let again = doses.firstIndex { $0.syncIdentifier == dose.syncIdentifier }
        XCTAssertNotNil(again, "the \(dose.type) of \(dose.startDate) did not go out again", file: file, line: line)
        XCTAssertLessThan(again ?? .max, doses.firstIndex { $0.type == later } ?? -1, "ahead of it", file: file, line: line)
    }

    func notifySoonAfterTheSuspend(_ hex: String) -> XCTestExpectation {
        let delivered = expectation(description: "notified after the answer")
        let link = link!
        link.script(CommandType.SUSPEND_PUMP, .fragments(["071c050000001800"])) {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                link.notify(hex)
                delivered.fulfill()
            }
        }
        return delivered
    }

    private static func heartbeat(naming record: Int) -> String {
        "200001" + (UInt64(record).toData(length: 2) + UInt64(251).toData(length: 2)).hexEncodedString()
    }

    private func resumeDatedAhead() throws -> DoseEntry {
        let state = activePatchState(patchId: 237, scheduledRate: 0.6, sequence: 513, reservoir: 143.95)
        alignPatchClock(state, patchTime: Self.patchTime(397_186_623))
        let suspendedAt = Date(timeIntervalSinceReferenceDate: Date.now.timeIntervalSinceReferenceDate.rounded(.down))
        state.basalDose = UnfinalizedDose(suspendStartTime: suspendedAt)
        state.basalState = .suspended
        makeManager(state)
        hostSuspendedSince = suspendedAt

        link.notify(PatchBytes.basalNotification(type: .STANDARD, sequence: 513, patchId: 237, start: Self.patchTime(397_186_623), rate: 0.6))
        settle()
        let resume = try XCTUnwrap(reports(of: .resume).first)
        XCTAssertEqual(resume.startDate, suspendedAt.addingTimeInterval(1), "dated ahead, in the next second")
        return resume
    }
}
