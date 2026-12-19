import LoopKit
@testable import MedtrumKit
import XCTest

final class ManagerUpgradeScenarioTests: MedtrumManagerTestCase {
    private static let patchId: UInt64 = 236
    private static let scheduledRate = 0.6

    private static let firstStatusRecord = 530

    private var patchClockAhead: TimeInterval = -5

    // MARK: Scenarios

    func testUpgradeMidPatchTakesThePatchUpAtTheFirstStatusRecord() throws {
        let t0 = Date.now
        let tempBasalStart = t0.addingTimeInterval(-10 * Self.minute)
        let legacyTempBasal: [String: Any] = [
            "type": DoseType.tempBasal.rawValue,
            "value": 1.2,
            "startDate": tempBasalStart,
            "estimatedEndDate": tempBasalStart.addingTimeInterval(30 * Self.minute),
            "deliveredUnits": 0.0,
            "insulinType": InsulinType.novolog.rawValue,
            "automatic": true
        ]
        makeManager(MedtrumPumpState(rawValue: try roundTripped(legacyState(
            at: t0,
            basalDose: legacyTempBasal,
            basalState: .tempBasal
        ))))
        try restart(from: pumpManager.rawState)

        let patchStart = onPatch(tempBasalStart.addingTimeInterval(-2))
        link.deliverFullStatus(notification: Self.status(
            bolus: (completed: true, delivered: 0.5),
            basal: (type: .ABSOLUTE_TEMP, start: patchStart, rate: 1.2, delivered: 0.2),
            reservoir: 120,
            storage: Self.firstStatusRecord
        ), duringReconnect: true)
        settle()

        XCTAssertEqual(pumpManager.state.sessionStartSequence, Self.firstStatusRecord, "taken up at the first status's record")
        XCTAssertEqual(pumpManager.state.currentSequenceNumber, Self.firstStatusRecord)

        let records = backlog(before: t0, through: Self.firstStatusRecord, patchStart: patchStart)
        for record in records {
            link.script(CommandType.GET_RECORD, record)
        }
        syncRecords()
        syncRecords()

        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, Self.firstStatusRecord)
        XCTAssertEqual(pumpManager.recordStore.records.count, 20)
        XCTAssertEqual(pumpManager.recordStore.records.filter { $0.kind == "BOLUS" }.map(\.outcome), [
            "unmatched",
            "unmatched",
            "unmatched",
            "unmatched",
            "unmatched"
        ])

        XCTAssertEqual(delegate.alerts.map(\.identifier.alertIdentifier), [])
        XCTAssertEqual(delegate.errors.count, 0)
        XCTAssertEqual(uncertainDeliveryErrors, 0)
        XCTAssertTrue(uncertain.isEmpty)
        XCTAssertFalse(pumpManager.state.deliveryIsUncertain)
        XCTAssertTrue(reports(of: .bolus).isEmpty)
        XCTAssertTrue(
            reports(of: .tempBasal).allSatisfy { $0.startDate == tempBasalStart && $0.isMutable },
            "only the running one, as running"
        )
        XCTAssertTrue(pumpManager.state.awaitingRecord.isEmpty)

        let running = pumpManager.state.basalDose
        XCTAssertEqual(running.type, .tempBasal)
        XCTAssertEqual(running.startDate, tempBasalStart)
        XCTAssertEqual(running.value, 1.2, accuracy: 0.001)
        XCTAssertFalse(running.isFinished)
        XCTAssertEqual(running.pumpStartTime, patchStart)
        XCTAssertEqual(pumpManager.state.basalState, .tempBasal)
    }

    func testUpgradeDuringABolusFinalizesItFromItsRecord() throws {
        let t0 = Date.now
        let bolusStart = t0.addingTimeInterval(-20)
        let legacyBolus: [String: Any] = [
            "type": DoseType.bolus.rawValue,
            "value": 1.0,
            "startDate": bolusStart,
            "estimatedEndDate": bolusStart.addingTimeInterval(60),
            "deliveredUnits": 0.3,
            "insulinType": InsulinType.novolog.rawValue,
            "automatic": false
        ]
        let scheduleStart = t0.addingTimeInterval(-Self.hour)
        let legacyBasal = Self.legacyKeys(
            of: UnfinalizedDose(basalRate: Self.scheduledRate, insulinType: .novolog, startDate: scheduleStart).rawValue
        )
        makeManager(MedtrumPumpState(rawValue: try roundTripped(legacyState(
            at: t0,
            bolusDose: legacyBolus,
            basalDose: legacyBasal,
            basalState: .active
        ))))

        let running = try XCTUnwrap(pumpManager.state.bolusDose, "the bolus carries over")
        XCTAssertEqual(running.startDate, bolusStart)
        XCTAssertFalse(running.isFinished)

        let patchScheduleStart = onPatch(scheduleStart)
        link.deliverFullStatus(notification: Self.status(
            bolus: (completed: false, delivered: 0.6),
            basal: (type: .STANDARD, start: patchScheduleStart, rate: Self.scheduledRate, delivered: 0.5),
            reservoir: 120,
            storage: Self.firstStatusRecord
        ), duringReconnect: true)
        settle()
        XCTAssertEqual(pumpManager.state.sessionStartSequence, Self.firstStatusRecord)

        link.notify(Self.status(bolus: (completed: true, delivered: 1.0), storage: Self.firstStatusRecord + 1))
        settle()
        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertEqual(pumpManager.state.awaitingRecord.count, 1)

        let first = Self.firstStatusRecord - 18
        for sequence in first ... Self.firstStatusRecord {
            if sequence == 525 {
                link.script(CommandType.GET_RECORD, PatchBytes.bolusRecord(
                    sequence: sequence,
                    patchId: Self.patchId,
                    start: onPatch(t0.addingTimeInterval(-30 * Self.minute)),
                    amount: 1.0,
                    delivered: 1.0
                ))
            } else {
                link.script(CommandType.GET_RECORD, PatchBytes.otherRecord(type: 5, sequence: sequence, patchId: Self.patchId))
            }
        }
        link.script(CommandType.GET_RECORD, PatchBytes.bolusRecord(
            sequence: Self.firstStatusRecord + 1,
            patchId: Self.patchId,
            start: onPatch(bolusStart.addingTimeInterval(-2)),
            amount: 1.0,
            delivered: 1.0
        ))
        syncRecords()
        syncRecords()
        syncRecords()

        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, Self.firstStatusRecord + 1)
        XCTAssertEqual(pumpManager.recordStore.records.first { $0.id == 525 }?.outcome, "unmatched")
        XCTAssertEqual(
            pumpManager.recordStore.records.first { $0.id == Self.firstStatusRecord + 1 }?.outcome,
            "finalized bolus \(bolusStart)"
        )

        XCTAssertEqual(Set(reports(of: .bolus).map(\.startDate)), [bolusStart])
        let finals = finals(of: reports(of: .bolus).first)
        XCTAssertEqual(finals.count, 1)
        XCTAssertEqual(finals.first?.deliveredUnits ?? 0, 1.0, accuracy: 0.001)
        XCTAssertTrue(pumpManager.state.awaitingRecord.isEmpty)

        XCTAssertEqual(delegate.alerts.map(\.identifier.alertIdentifier), [])
        XCTAssertEqual(uncertainDeliveryErrors, 0)
        XCTAssertTrue(uncertain.isEmpty)
    }

    func testUpgradeDuringABolusTakesNotTheRecordOfOneCancelledBeforeIt() throws {
        let t0 = Date.now
        let bolusStart = t0.addingTimeInterval(-20)
        let scheduleStart = makeManagerWithReleasedBolus(1.0, since: bolusStart, at: t0)

        deliverFirstStatus(bolus: (completed: false, delivered: 0.6), scheduleStart: scheduleStart)
        XCTAssertEqual(pumpManager.state.sessionStartSequence, Self.firstStatusRecord)
        XCTAssertNotNil(pumpManager.state.bolusDose)

        link.notify(Self.status(bolus: (completed: true, delivered: 1.0), storage: Self.firstStatusRecord + 1))
        settle()
        XCTAssertNil(pumpManager.state.bolusDose)

        let ownStart = onPatch(bolusStart.addingTimeInterval(-2))
        let cancelled = Self.firstStatusRecord
        let own = Self.firstStatusRecord + 1
        scriptBacklog(through: own, bolusRecords: [
            cancelled: (start: ownStart.addingTimeInterval(-30), amount: 1.0, delivered: 0.2),
            own: (start: ownStart, amount: 1.0, delivered: 1.0)
        ])
        syncRecords()
        syncRecords()
        syncRecords()

        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, own)
        XCTAssertEqual(outcome(of: cancelled), "unmatched")
        XCTAssertEqual(outcome(of: own), "finalized bolus \(bolusStart)")
        assertFinal(ofTheBolusOf: bolusStart, delivered: 1.0)
        XCTAssertEqual(uncertainDeliveryErrors, 0)
        XCTAssertTrue(uncertain.isEmpty)
    }

    func testUpgradeAfterABolusRanItsCourseFinalizesItFromItsOwnRecordInTheBacklog() throws {
        let t0 = Date.now
        let bolusStart = t0.addingTimeInterval(-10 * Self.minute)
        let scheduleStart = makeManagerWithReleasedBolus(1.0, since: bolusStart, at: t0)

        deliverFirstStatus(bolus: (completed: true, delivered: 1.0), scheduleStart: scheduleStart)
        XCTAssertNil(pumpManager.state.bolusDose, "past its deadline: over, its end unseen")
        XCTAssertEqual(pumpManager.state.awaitingRecord.first?.snapshot.finishReason, .completionNotSeen)
        XCTAssertEqual(uncertainDeliveryErrors, 0, "its record is still to be read")
        XCTAssertTrue(uncertain.isEmpty)

        let ownStart = onPatch(bolusStart.addingTimeInterval(-2))
        let cancelled = Self.firstStatusRecord - 2
        let own = Self.firstStatusRecord - 1
        scriptBacklog(through: Self.firstStatusRecord, bolusRecords: [
            cancelled: (start: ownStart.addingTimeInterval(-30), amount: 1.0, delivered: 0.2),
            own: (start: ownStart, amount: 1.0, delivered: 1.0)
        ])
        syncRecords()
        syncRecords()

        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, Self.firstStatusRecord)
        XCTAssertEqual(outcome(of: cancelled), "unmatched")
        XCTAssertEqual(outcome(of: own), "kept for bolus \(bolusStart)", "finalizing it once the newest is read")
        assertFinal(ofTheBolusOf: bolusStart, delivered: 1.0)
        XCTAssertEqual(uncertainDeliveryErrors, 0)
        XCTAssertTrue(uncertain.isEmpty)
    }

    func testUpgradeAfterABolusRanItsCourseTakesTheNewerOfTwoRecordsInItsWindow() throws {
        let t0 = Date.now
        let bolusStart = t0.addingTimeInterval(-10 * Self.minute)
        let scheduleStart = makeManagerWithReleasedBolus(1.0, since: bolusStart, at: t0)
        deliverFirstStatus(bolus: (completed: true, delivered: 1.0), scheduleStart: scheduleStart)
        XCTAssertNil(pumpManager.state.bolusDose)

        let ownStart = onPatch(bolusStart.addingTimeInterval(-2))
        let cancelled = Self.firstStatusRecord - 1
        let own = Self.firstStatusRecord
        scriptBacklog(through: Self.firstStatusRecord, bolusRecords: [
            cancelled: (start: ownStart.addingTimeInterval(-6), amount: 1.0, delivered: 0.1),
            own: (start: ownStart, amount: 1.0, delivered: 1.0)
        ])
        syncRecords()
        syncRecords()

        XCTAssertEqual(outcome(of: cancelled), "kept for bolus \(bolusStart)", "a newer one may follow")
        XCTAssertEqual(outcome(of: own), "finalized bolus \(bolusStart)")
        assertFinal(ofTheBolusOf: bolusStart, delivered: 1.0)
        XCTAssertEqual(uncertainDeliveryErrors, 0)
        XCTAssertTrue(uncertain.isEmpty)
    }

    func testUpgradeAfterABolusRanItsCourseTakesNoRecordKeptWithTheNewestUnread() throws {
        let t0 = Date.now
        let bolusStart = t0.addingTimeInterval(-10 * Self.minute)
        let scheduleStart = makeManagerWithReleasedBolus(1.0, since: bolusStart, at: t0)
        deliverFirstStatus(bolus: (completed: true, delivered: 1.0), scheduleStart: scheduleStart)

        let own = Self.firstStatusRecord - 1
        scriptBacklog(from: Self.firstStatusRecord - 19, through: own, bolusRecords: [
            own: (start: onPatch(bolusStart.addingTimeInterval(-2)), amount: 1.0, delivered: 0.9)
        ])
        link.script(CommandType.GET_RECORD, .timeout)
        syncRecords()
        syncRecords()
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, own)
        XCTAssertEqual(outcome(of: own), "kept for bolus \(bolusStart)")
        XCTAssertTrue(finals(of: reports(of: .bolus).first).isEmpty)

        advanceClock(by: MedtrumPumpManager.awaitingRecordMaximumWait + Self.minute)
        link.onQueue {
            RecordSyncer.finalizeOverdueDosesUnread(pumpManager: self.pumpManager)
        }
        settle()

        assertFinalByEstimate(ofTheBolusOf: bolusStart, delivered: 1.0)
        XCTAssertNil(pumpManager.state.releasedBolusBacklogRecord)
    }

    func testUpgradeAsABolusCompletesWaitsForItsDeadlineThenItsOwnRecord() throws {
        let t0 = Date.now
        let bolusStart = t0.addingTimeInterval(-40)
        let scheduleStart = makeManagerWithReleasedBolus(1.0, since: bolusStart, at: t0)
        deliverFirstStatus(bolus: (completed: true, delivered: 1.0), scheduleStart: scheduleStart)

        let running = try XCTUnwrap(pumpManager.state.bolusDose, "still in progress: the completion may be the last bolus's")
        XCTAssertFalse(running.isFinished)
        syncRecords()
        XCTAssertFalse(link.writtenCommands.contains(CommandType.GET_RECORD))

        let deadline = running.deliveryDeadline(of: running.snapshot)
        advanceClock(by: deadline.timeIntervalSince(pumpManager.now()) + 1)
        deliverFirstStatus(bolus: (completed: true, delivered: 1.0), scheduleStart: scheduleStart)
        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertEqual(pumpManager.state.awaitingRecord.first?.snapshot.finishReason, .completionNotSeen)
        XCTAssertEqual(uncertainDeliveryErrors, 0, "its record is still to be read")
        XCTAssertTrue(uncertain.isEmpty)

        let own = Self.firstStatusRecord
        scriptBacklog(through: own, bolusRecords: [
            own: (start: onPatch(bolusStart.addingTimeInterval(-2)), amount: 1.0, delivered: 1.0)
        ])
        syncRecords()
        syncRecords()

        XCTAssertEqual(outcome(of: own), "finalized bolus \(bolusStart)")
        assertFinal(ofTheBolusOf: bolusStart, delivered: 1.0)
        XCTAssertEqual(uncertainDeliveryErrors, 0)
        XCTAssertTrue(uncertain.isEmpty)
    }

    func testNoRecordIsReadUntilAStatusNamesTheNewestRecord() throws {
        let t0 = Date.now
        let scheduleStart = makeManagerWithReleasedBolus(nil, since: t0, at: t0)
        let patchScheduleStart = onPatch(scheduleStart)

        link.notify(PatchBytes.basalNotification(
            type: .STANDARD,
            sequence: Self.firstStatusRecord,
            patchId: Self.patchId,
            start: patchScheduleStart,
            rate: Self.scheduledRate,
            delivered: 0.5
        ))
        settle()
        XCTAssertNil(pumpManager.state.sessionStartSequence)
        XCTAssertEqual(pumpManager.state.currentSequenceNumber, 0)

        syncRecords()
        XCTAssertFalse(link.writtenCommands.contains(CommandType.GET_RECORD))

        deliverFirstStatus(bolus: (completed: true, delivered: 0.5), scheduleStart: scheduleStart)
        XCTAssertEqual(pumpManager.state.sessionStartSequence, Self.firstStatusRecord)
        XCTAssertEqual(pumpManager.state.currentSequenceNumber, Self.firstStatusRecord)
    }

    func testReleasedStateDecodesAndSavesAgainAsItWas() throws {
        let t0 = Date.now
        let bolusStart = t0.addingTimeInterval(-20)
        let bolus = Self.releasedBolus(1.5, since: bolusStart)
        let tempBasalStart = t0.addingTimeInterval(-10 * Self.minute)
        let tempBasal: [String: Any] = [
            "type": DoseType.tempBasal.rawValue,
            "value": 1.2,
            "startDate": tempBasalStart,
            "estimatedEndDate": tempBasalStart.addingTimeInterval(30 * Self.minute),
            "deliveredUnits": 0.0,
            "insulinType": InsulinType.novolog.rawValue,
            "automatic": true
        ]
        let released = try roundTripped(legacyState(at: t0, bolusDose: bolus, basalDose: tempBasal, basalState: .tempBasal))

        let state = MedtrumPumpState(rawValue: released)
        let running = try XCTUnwrap(state.bolusDose)
        XCTAssertEqual(running.value, 1.5, accuracy: 0.001)
        XCTAssertEqual(running.deliveredUnits, 0.3, accuracy: 0.001)
        XCTAssertEqual(running.confirmation, .confirmed)
        XCTAssertFalse(running.isFinished)
        XCTAssertEqual(running.sentAt, bolusStart, "dated as its answer came: sent then, as far as its record is matched")
        XCTAssertNil(running.snapshot.sequenceAtSend)
        XCTAssertNil(running.recordSequence)
        XCTAssertEqual(state.basalDose.type, .tempBasal)
        XCTAssertNil(state.basalDose.pumpStartTime)
        XCTAssertNil(state.sessionStartSequence, "taken from the next status")
        XCTAssertEqual(state.currentSequenceNumber, 0)
        XCTAssertEqual(state.syncedSequenceNumber, 0)
        XCTAssertNil(state.sequenceConfirmedAt)
        XCTAssertTrue(state.awaitingRecord.isEmpty)
        XCTAssertNil(state.pendingBolus)
        XCTAssertNil(state.unconfirmedTempBasal)
        XCTAssertFalse(state.deliveryIsUncertain)

        let saved = state.rawValue
        XCTAssertNil(saved["sessionStartSequence"], "not saved until known")
        for (key, value) in released where key != "bolusDose" {
            XCTAssertEqual(saved[key] as? NSObject, value as? NSObject, "\(key) saved again as it was")
        }
        XCTAssertEqual(saved["bolusDose"] as? NSDictionary, bolus.merging(["sentAt": bolusStart]) { $1 } as NSDictionary)
    }

    // MARK: Its record past the session start; the newest in the backlog

    func testUpgradeDuringABolusTakesItsRecordPastTheSessionStartStartingAfterItsAnswer() throws {
        assertRecordPastTheSessionStartFinalizes(startingAfterItsAnswer: 4)
    }

    func testUpgradeDuringABolusTakesItsRecordPastTheSessionStartWithTheSkewOff() throws {
        patchClockAhead = 8
        assertRecordPastTheSessionStartFinalizes(startingAfterItsAnswer: 10)
    }

    func testUpgradeDuringABolusWaitsPastAStaleCompletionForItsOwnRecord() throws {
        assertStaleCompletionWaitsForItsOwnRecord(seenDelivering: true)
    }

    func testUpgradeAsABolusCompletesWaitsPastItsStaleCompletionForItsOwnRecord() throws {
        assertStaleCompletionWaitsForItsOwnRecord(seenDelivering: false)
    }

    func testUpgradeAfterABolusRanItsCourseTakesItsOwnRecordOverANearerOneBeforeIt() throws {
        let (bolusStart, cancelled, own) = makeManagerAfterABolusRanItsCourseWithTwoRecords(newest: Self.firstStatusRecord)
        scriptBacklog(through: Self.firstStatusRecord, bolusRecords: [cancelled.sequence: cancelled.record, own.sequence: own.record])
        syncRecords()
        syncRecords()

        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, Self.firstStatusRecord)
        XCTAssertEqual(outcome(of: cancelled.sequence), "kept for bolus \(bolusStart)", "a newer one may follow")
        XCTAssertEqual(outcome(of: own.sequence), "finalized bolus \(bolusStart)")
        assertFinal(ofTheBolusOf: bolusStart, delivered: 0.95)
        XCTAssertEqual(uncertainDeliveryErrors, 0)
        XCTAssertTrue(uncertain.isEmpty)
    }

    func testUpgradeAfterABolusRanItsCourseKeepsItsBacklogRecordOverARestart() throws {
        let (bolusStart, cancelled, own) = makeManagerAfterABolusRanItsCourseWithTwoRecords(newest: Self.firstStatusRecord - 1)
        scriptBacklog(
            from: Self.firstStatusRecord - 19,
            through: own.sequence,
            bolusRecords: [cancelled.sequence: cancelled.record, own.sequence: own.record]
        )
        link.script(CommandType.GET_RECORD, .timeout)
        syncRecords()
        syncRecords()
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, own.sequence)
        XCTAssertEqual(outcome(of: own.sequence), "kept for bolus \(bolusStart)")
        XCTAssertEqual(pumpManager.state.releasedBolusBacklogRecord?.sequence, own.sequence)
        XCTAssertTrue(finals(of: reports(of: .bolus).first).isEmpty)

        try restart(from: pumpManager.rawState)
        XCTAssertEqual(pumpManager.state.releasedBolusBacklogRecord?.sequence, own.sequence, "saved")

        link.notify(Self.status(storage: Self.firstStatusRecord))
        settle()
        link.script(CommandType.GET_RECORD, PatchBytes.otherRecord(type: 5, sequence: Self.firstStatusRecord, patchId: Self.patchId))
        syncRecords()

        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, Self.firstStatusRecord)
        assertFinal(ofTheBolusOf: bolusStart, delivered: 0.95)
        XCTAssertNil(pumpManager.state.releasedBolusBacklogRecord)
        XCTAssertEqual(uncertainDeliveryErrors, 0)
    }

    func testUpgradeAfterABolusRanItsCourseWithNoRecordOfItGoesFinalByEstimateUncertain() throws {
        let t0 = Date.now
        let bolusStart = t0.addingTimeInterval(-10 * Self.minute)
        let scheduleStart = makeManagerWithReleasedBolus(1.0, since: bolusStart, at: t0)
        deliverFirstStatus(bolus: (completed: true, delivered: 1.0), scheduleStart: scheduleStart)

        scriptBacklog(through: Self.firstStatusRecord, bolusRecords: [:])
        syncRecords()
        syncRecords()
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, Self.firstStatusRecord)
        XCTAssertTrue(finals(of: reports(of: .bolus).first).isEmpty)
        XCTAssertEqual(uncertainDeliveryErrors, 0, "its record not overdue yet")
        XCTAssertTrue(uncertain.isEmpty)

        advanceClock(by: MedtrumPumpManager.awaitingRecordMaximumWait + Self.minute)
        link.onQueue {
            RecordSyncer.finalizeOverdueDosesUnread(pumpManager: self.pumpManager)
        }
        settle()

        assertFinalByEstimate(ofTheBolusOf: bolusStart, delivered: 1.0)
    }

    func testNoCommandAnswerMovesTheCursorUntilAStatusNamesTheNewestRecord() throws {
        let t0 = Date.now
        makeManagerWithReleasedBolus(nil, since: t0, at: t0)

        link.script(CommandType.SET_TEMP_BASAL, PatchBytes.segmentAnswer(
            command: CommandType.SET_TEMP_BASAL,
            type: .ABSOLUTE_TEMP,
            rate: 2.1,
            sequence: Self.firstStatusRecord,
            patchId: Self.patchId,
            start: onPatch(t0)
        ))
        XCTAssertNil(commandTempBasal(2.1, duration: 30 * Self.minute))
        settle()
        XCTAssertEqual(pumpManager.state.basalDose.type, .tempBasal)

        XCTAssertNil(pumpManager.state.sessionStartSequence)
        XCTAssertEqual(pumpManager.state.currentSequenceNumber, 0)
        XCTAssertNil(pumpManager.state.sequenceConfirmedAt)
        syncRecords()
        XCTAssertFalse(link.writtenCommands.contains(CommandType.GET_RECORD))
    }

    // MARK: Rule A's bounds, rule B's gate and window, a final by estimate explaining later records

    func testUpgradeAfterABolusRanItsCourseLeavesALaterLostAnswerBolusItsRecord() throws {
        let t0 = Date.now
        let bolusStart = t0.addingTimeInterval(-10 * Self.minute)
        let scheduleStart = makeManagerWithReleasedBolus(1.0, since: bolusStart, at: t0)
        deliverFirstStatus(bolus: (completed: true, delivered: 1.0), scheduleStart: scheduleStart)
        XCTAssertEqual(pumpManager.state.awaitingRecord.first?.snapshot.finishReason, .completionNotSeen)

        let lostAnswer = try sendLostAnswerBolus(1.0, completingWithRecord: Self.firstStatusRecord + 1)

        let own = Self.firstStatusRecord - 1
        let lostAnswersRecord = Self.firstStatusRecord + 1
        scriptBacklog(through: lostAnswersRecord, bolusRecords: [
            own: (start: onPatch(bolusStart.addingTimeInterval(3)), amount: 1.0, delivered: 0.95),
            lostAnswersRecord: (start: onPatch(lostAnswer.sentAt.addingTimeInterval(1)), amount: 1.0, delivered: 1.0)
        ])
        syncRecords()
        syncRecords()
        syncRecords()

        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, lostAnswersRecord)
        XCTAssertEqual(outcome(of: own), "kept for bolus \(bolusStart)")
        XCTAssertEqual(outcome(of: lostAnswersRecord), "finalized bolus \(lostAnswer.start)")
        XCTAssertEqual(finalDelivered(ofTheBolusOf: bolusStart), [0.95], "from its own record")
        XCTAssertEqual(finalDelivered(ofTheBolusOf: lostAnswer.start), [1.0], "from its record")
        XCTAssertTrue(pumpManager.state.awaitingRecord.allSatisfy(\.isFinalized))
        XCTAssertEqual(delegate.alerts.map(\.identifier.alertIdentifier), [])
        XCTAssertEqual(uncertainDeliveryErrors, 1, "the lost answer, once")
        XCTAssertEqual(uncertain.map(\.cause), [.unanswered])
        XCTAssertEqual(uncertain.first?.phase, .settled(.byRecord))
    }

    func testUpgradeAsABolusCompletesLeavesALaterLostAnswerBolusItsRecord() throws {
        let t0 = Date.now
        let bolusStart = t0.addingTimeInterval(-20)
        makeManagerWithReleasedBolus(1.0, since: bolusStart, at: t0)
        link.notify(Self.status(bolus: (completed: true, delivered: 1.0), storage: Self.firstStatusRecord))
        settle()
        XCTAssertEqual(pumpManager.state.sessionStartSequence, Self.firstStatusRecord)
        XCTAssertEqual(pumpManager.state.awaitingRecord.first?.snapshot.finishReason, .completed)

        let lostAnswer = try sendLostAnswerBolus(1.0, completingWithRecord: Self.firstStatusRecord + 1)
        let waiting = try XCTUnwrap(pumpManager.state.awaitingRecord.first { $0.startDate == bolusStart })
        XCTAssertLessThan(lostAnswer.sentAt.addingTimeInterval(1), waiting.deliveryDeadline(of: waiting.snapshot))

        let own = Self.firstStatusRecord
        let lostAnswersRecord = Self.firstStatusRecord + 1
        scriptBacklog(through: lostAnswersRecord, bolusRecords: [
            own: (start: onPatch(bolusStart.addingTimeInterval(-2)), amount: 1.0, delivered: 1.0),
            lostAnswersRecord: (start: onPatch(lostAnswer.sentAt.addingTimeInterval(1)), amount: 1.0, delivered: 1.0)
        ])
        syncRecords()
        syncRecords()
        syncRecords()

        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, lostAnswersRecord)
        XCTAssertEqual(outcome(of: own), "unmatched", "at the session start: history")
        XCTAssertEqual(outcome(of: lostAnswersRecord), "finalized bolus \(lostAnswer.start)")
        XCTAssertEqual(finalDelivered(ofTheBolusOf: lostAnswer.start), [1.0])
        XCTAssertEqual(uncertain.first?.phase, .settled(.byRecord))
        XCTAssertEqual(finalDelivered(ofTheBolusOf: bolusStart), [], "waits for its record")

        advanceClock(by: MedtrumPumpManager.awaitingRecordMaximumWait + Self.minute)
        link.onQueue {
            RecordSyncer.finalizeOverdueDosesUnread(pumpManager: self.pumpManager)
        }
        settle()

        XCTAssertEqual(finalDelivered(ofTheBolusOf: bolusStart), [1.0], "as its completion said")
        XCTAssertTrue(pumpManager.state.awaitingRecord.allSatisfy(\.isFinalized))
        XCTAssertEqual(delegate.alerts.map(\.identifier.alertIdentifier), [])
        XCTAssertEqual(uncertainDeliveryErrors, 1, "the lost answer, once")
        XCTAssertEqual(uncertain.map(\.cause), [.unanswered])
    }

    func testUpgradeDuringABolusTakesNoRecordStartingWellBeforeItWentOut() {
        let t0 = Date.now
        let bolusStart = t0.addingTimeInterval(-20)
        let scheduleStart = makeManagerWithReleasedBolus(1.0, since: bolusStart, at: t0)
        deliverFirstStatus(bolus: (completed: false, delivered: 0.6), scheduleStart: scheduleStart)

        let before = Self.firstStatusRecord + 1
        let own = Self.firstStatusRecord + 2
        link.notify(Self.status(bolus: (completed: true, delivered: 1.0), storage: own))
        settle()
        XCTAssertNil(pumpManager.state.bolusDose)

        let beforeStart = onPatch(bolusStart.addingTimeInterval(-2 * Self.minute))
        scriptBacklog(through: own, bolusRecords: [
            before: (start: beforeStart, amount: 1.0, delivered: 1.0),
            own: (start: onPatch(bolusStart.addingTimeInterval(-2)), amount: 1.0, delivered: 0.95)
        ])
        syncRecords()
        syncRecords()
        syncRecords()

        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, own)
        XCTAssertEqual(outcome(of: before), "unmatched")
        XCTAssertEqual(outcome(of: own), "finalized bolus \(bolusStart)")
        XCTAssertEqual(finalDelivered(ofTheBolusOf: bolusStart), [0.95], "from its own record")
        XCTAssertEqual(delegate.alerts.map(\.identifier.alertIdentifier), [
            "com.nightscout.medtrumkit.bolus-not-counted.\(Int(beforeStart.addingTimeInterval(-patchClockAhead).timeIntervalSince1970))"
        ])
        XCTAssertEqual(uncertainDeliveryErrors, 0)
    }

    func testUpgradeAsABolusCompletesFinalByEstimateTellsOfALaterBolusOfItsAmount() {
        let t0 = Date.now
        let bolusStart = t0.addingTimeInterval(-20)
        makeManagerWithReleasedBolus(1.0, since: bolusStart, at: t0)
        link.notify(Self.status(bolus: (completed: true, delivered: 1.0), storage: Self.firstStatusRecord))
        settle()

        scriptBacklog(through: Self.firstStatusRecord, bolusRecords: [
            Self.firstStatusRecord: (start: onPatch(bolusStart.addingTimeInterval(-2)), amount: 1.0, delivered: 1.0)
        ])
        syncRecords()
        syncRecords()
        XCTAssertEqual(outcome(of: Self.firstStatusRecord), "unmatched")

        advanceClock(by: MedtrumPumpManager.awaitingRecordMaximumWait + Self.minute)
        link.onQueue {
            RecordSyncer.finalizeOverdueDosesUnread(pumpManager: self.pumpManager)
        }
        settle()
        XCTAssertEqual(finalDelivered(ofTheBolusOf: bolusStart), [1.0])
        XCTAssertEqual(pumpManager.state.bolusesFinalWithoutRecord.map(\.datedByItsAnswer), [true])
        XCTAssertEqual(delegate.alerts.map(\.identifier.alertIdentifier), [])

        let later = Self.firstStatusRecord + 1
        let laterStart = onPatch(pumpManager.now())
        link.notify(Self.status(storage: later))
        settle()
        link.script(CommandType.GET_RECORD, PatchBytes.bolusRecord(
            sequence: later,
            patchId: Self.patchId,
            start: laterStart,
            amount: 1.0,
            delivered: 1.0
        ))
        syncRecords()

        XCTAssertEqual(outcome(of: later), "unmatched")
        XCTAssertEqual(delegate.alerts.map(\.identifier.alertIdentifier), [
            "com.nightscout.medtrumkit.bolus-not-counted.\(Int(laterStart.addingTimeInterval(-patchClockAhead).timeIntervalSince1970))"
        ])
        XCTAssertEqual(pumpManager.state.bolusesFinalWithoutRecord.count, 1, "still waiting for its own")
    }

    func testUpgradeAfterABolusRanItsCourseTakesABacklogRecordStarting9sBeforeItsAnswer() {
        assertBacklogRecord(startingBeforeItsAnswer: 9, isTaken: true)
    }

    func testUpgradeAfterABolusRanItsCourseTakesNoBacklogRecordStarting11sBeforeItsAnswer() {
        assertBacklogRecord(startingBeforeItsAnswer: 11, isTaken: false)
    }

    func testUpgradeDuringABolusEndingUnseenTakesNoBacklogRecord() throws {
        let t0 = Date.now
        let bolusStart = t0.addingTimeInterval(-20)
        let scheduleStart = makeManagerWithReleasedBolus(1.0, since: bolusStart, at: t0)
        deliverFirstStatus(bolus: (completed: false, delivered: 0.6), scheduleStart: scheduleStart)

        let running = try XCTUnwrap(pumpManager.state.bolusDose)
        advanceClock(by: running.deliveryDeadline(of: running.snapshot).timeIntervalSince(pumpManager.now()) + 1)
        deliverFirstStatus(bolus: (completed: true, delivered: 1.0), scheduleStart: scheduleStart)
        XCTAssertNil(pumpManager.state.bolusDose)
        let ended = try XCTUnwrap(pumpManager.state.awaitingRecord.first).snapshot
        XCTAssertEqual(ended.finishReason, .completionNotSeen)
        XCTAssertNotNil(ended.lastProgressAt)

        let ownStart = onPatch(bolusStart.addingTimeInterval(-2))
        let cancelled = Self.firstStatusRecord
        scriptBacklog(through: cancelled, bolusRecords: [
            cancelled: (start: ownStart.addingTimeInterval(-4), amount: 1.0, delivered: 0.1)
        ])
        syncRecords()
        syncRecords()
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, cancelled)
        XCTAssertEqual(outcome(of: cancelled), "unmatched")
        XCTAssertNil(pumpManager.state.releasedBolusBacklogRecord)
        XCTAssertEqual(finalDelivered(ofTheBolusOf: bolusStart), [], "waits for its own")

        let own = Self.firstStatusRecord + 1
        link.notify(Self.status(storage: own))
        settle()
        link.script(CommandType.GET_RECORD, PatchBytes.bolusRecord(
            sequence: own,
            patchId: Self.patchId,
            start: ownStart,
            amount: 1.0,
            delivered: 1.0
        ))
        syncRecords()

        XCTAssertEqual(outcome(of: own), "finalized bolus \(bolusStart)")
        assertFinal(ofTheBolusOf: bolusStart, delivered: 1.0)
        XCTAssertEqual(uncertainDeliveryErrors, 0)
        XCTAssertTrue(uncertain.isEmpty)
    }

    func testUpgradeAfterABolusRanItsCourseTakesNoRecordPastTheSessionStart() {
        let t0 = Date.now
        let bolusStart = t0.addingTimeInterval(-10 * Self.minute)
        let scheduleStart = makeManagerWithReleasedBolus(1.0, since: bolusStart, at: t0)
        deliverFirstStatus(bolus: (completed: true, delivered: 1.0), scheduleStart: scheduleStart)
        XCTAssertEqual(pumpManager.state.awaitingRecord.first?.snapshot.finishReason, .completionNotSeen)

        let own = Self.firstStatusRecord - 1
        let past = Self.firstStatusRecord + 1
        link.notify(Self.status(storage: past))
        settle()

        let pastStart = onPatch(bolusStart.addingTimeInterval(3))
        scriptBacklog(through: past, bolusRecords: [
            own: (start: onPatch(bolusStart.addingTimeInterval(-2)), amount: 1.0, delivered: 0.95),
            past: (start: pastStart, amount: 1.0, delivered: 1.0)
        ])
        syncRecords()
        syncRecords()
        syncRecords()

        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, past)
        XCTAssertEqual(outcome(of: own), "kept for bolus \(bolusStart)")
        XCTAssertEqual(outcome(of: past), "unmatched")
        XCTAssertEqual(finalDelivered(ofTheBolusOf: bolusStart), [0.95], "from its own record")
        XCTAssertTrue(pumpManager.state.awaitingRecord.allSatisfy(\.isFinalized))
        XCTAssertEqual(delegate.alerts.map(\.identifier.alertIdentifier), [
            "com.nightscout.medtrumkit.bolus-not-counted.\(Int(pastStart.addingTimeInterval(-patchClockAhead).timeIntervalSince1970))"
        ])
        XCTAssertEqual(uncertainDeliveryErrors, 0)
    }

    func testUpgradeAfterABolusRanItsCourseWithNoRecordOfItTellsOfALaterRecordOfItsAmount() {
        let t0 = Date.now
        let bolusStart = t0.addingTimeInterval(-10 * Self.minute)
        let scheduleStart = makeManagerWithReleasedBolus(1.0, since: bolusStart, at: t0)
        deliverFirstStatus(bolus: (completed: true, delivered: 1.0), scheduleStart: scheduleStart)
        XCTAssertEqual(pumpManager.state.awaitingRecord.first?.snapshot.finishReason, .completionNotSeen)

        let later = Self.firstStatusRecord + 1
        link.notify(Self.status(storage: later))
        settle()

        let laterStart = onPatch(t0.addingTimeInterval(-Self.minute))
        scriptBacklog(through: later, bolusRecords: [
            later: (start: laterStart, amount: 1.0, delivered: 1.0)
        ])
        syncRecords()
        syncRecords()
        syncRecords()

        let notCounted =
            "com.nightscout.medtrumkit.bolus-not-counted.\(Int(laterStart.addingTimeInterval(-patchClockAhead).timeIntervalSince1970))"
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, later)
        XCTAssertEqual(outcome(of: later), "unmatched")
        XCTAssertTrue(pumpManager.state.possibleBolusRecords.isEmpty)
        XCTAssertEqual(delegate.alerts.map(\.identifier.alertIdentifier), [notCounted])
        XCTAssertEqual(finalDelivered(ofTheBolusOf: bolusStart), [], "its record not overdue yet")

        advanceClock(by: MedtrumPumpManager.awaitingRecordMaximumWait + Self.minute)
        link.onQueue {
            RecordSyncer.finalizeOverdueDosesUnread(pumpManager: self.pumpManager)
        }
        settle()

        XCTAssertEqual(finalDelivered(ofTheBolusOf: bolusStart), [1.0])
        XCTAssertTrue(pumpManager.state.awaitingRecord.allSatisfy(\.isFinalized))
        XCTAssertEqual(pumpManager.state.bolusesFinalWithoutRecord.map(\.datedByItsAnswer), [true])
        XCTAssertNil(pumpManager.state.bolusesFinalWithoutRecord.first?.taken, "the record is not its own")
        XCTAssertEqual(
            delegate.alerts.map(\.identifier.alertIdentifier).filter { $0.hasPrefix("com.nightscout.medtrumkit.bolus-") },
            [notCounted]
        )
        XCTAssertEqual(uncertain.map(\.cause), [.endNotSeen])
    }

    // MARK: Helpers

    private func assertBacklogRecord(
        startingBeforeItsAnswer lead: TimeInterval,
        isTaken: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let t0 = Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded(.down))
        let bolusStart = t0.addingTimeInterval(-10 * Self.minute)
        let scheduleStart = makeManagerWithReleasedBolus(1.0, since: bolusStart, at: t0)
        deliverFirstStatus(bolus: (completed: true, delivered: 1.0), scheduleStart: scheduleStart)
        XCTAssertEqual(pumpManager.state.patchClockSkew, patchClockAhead, file: file, line: line)

        let record = Self.firstStatusRecord
        scriptBacklog(through: record, bolusRecords: [
            record: (start: onPatch(bolusStart.addingTimeInterval(-lead)), amount: 1.0, delivered: 0.95)
        ])
        syncRecords()
        syncRecords()
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, record, file: file, line: line)

        guard !isTaken else {
            XCTAssertEqual(outcome(of: record), "finalized bolus \(bolusStart)", file: file, line: line)
            assertFinal(ofTheBolusOf: bolusStart, delivered: 0.95, file: file, line: line)
            XCTAssertEqual(uncertainDeliveryErrors, 0, file: file, line: line)
            return
        }
        XCTAssertEqual(outcome(of: record), "unmatched", file: file, line: line)
        XCTAssertEqual(finalDelivered(ofTheBolusOf: bolusStart), [], file: file, line: line)

        advanceClock(by: MedtrumPumpManager.awaitingRecordMaximumWait + Self.minute)
        link.onQueue {
            RecordSyncer.finalizeOverdueDosesUnread(pumpManager: self.pumpManager)
        }
        settle()
        assertFinalByEstimate(ofTheBolusOf: bolusStart, delivered: 1.0, file: file, line: line)
    }

    private func sendLostAnswerBolus(_ units: Double, completingWithRecord record: Int) throws -> (start: Date, sentAt: Date) {
        advanceClock(by: 1)
        link.script(CommandType.SET_BOLUS, .timeout)
        XCTAssertTrue(isUncertainDelivery(commandBolus(units)))
        settle()
        let running = try XCTUnwrap(pumpManager.state.bolusDose)
        XCTAssertEqual(running.confirmation, .uncertain)
        let sentAt = try XCTUnwrap(running.snapshot.sentAt)

        advanceClock(by: 30)
        link.notify(Self.status(bolus: (completed: true, delivered: units), storage: record))
        settle()
        XCTAssertNil(pumpManager.state.bolusDose)
        return (running.startDate, sentAt)
    }

    private func finalDelivered(ofTheBolusOf start: Date) -> [Double] {
        finals(of: reports(of: .bolus).first { $0.startDate == start }).map { (($0.deliveredUnits ?? -1) * 100).rounded() / 100 }
    }

    private func assertRecordPastTheSessionStartFinalizes(
        startingAfterItsAnswer offset: TimeInterval,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let t0 = Date.now
        let bolusStart = t0.addingTimeInterval(-20)
        let scheduleStart = makeManagerWithReleasedBolus(1.0, since: bolusStart, at: t0)
        deliverFirstStatus(bolus: (completed: false, delivered: 0.6), scheduleStart: scheduleStart)

        let own = Self.firstStatusRecord + 1
        link.notify(Self.status(bolus: (completed: true, delivered: 1.0), storage: own))
        settle()
        XCTAssertNil(pumpManager.state.bolusDose, file: file, line: line)

        scriptBacklog(through: own, bolusRecords: [
            own: (start: onPatch(bolusStart.addingTimeInterval(offset)), amount: 1.0, delivered: 1.0)
        ])
        syncRecords()
        syncRecords()
        syncRecords()

        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, own, file: file, line: line)
        XCTAssertEqual(outcome(of: own), "finalized bolus \(bolusStart)", file: file, line: line)
        assertFinal(ofTheBolusOf: bolusStart, delivered: 1.0, file: file, line: line)
        XCTAssertEqual(uncertainDeliveryErrors, 0, file: file, line: line)
        XCTAssertTrue(uncertain.isEmpty, file: file, line: line)
    }

    private func assertStaleCompletionWaitsForItsOwnRecord(
        seenDelivering: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let t0 = Date.now
        let bolusStart = t0.addingTimeInterval(-20)
        let scheduleStart = makeManagerWithReleasedBolus(1.0, since: bolusStart, at: t0)
        if seenDelivering {
            deliverFirstStatus(bolus: (completed: false, delivered: 0.6), scheduleStart: scheduleStart)
        }

        let cancelled = Self.firstStatusRecord
        let own = Self.firstStatusRecord + 1
        link.notify(Self.status(bolus: (completed: true, delivered: 1.0), storage: cancelled))
        settle()
        XCTAssertNil(pumpManager.state.bolusDose, file: file, line: line)
        XCTAssertEqual(pumpManager.state.sessionStartSequence, cancelled, file: file, line: line)

        let ownStart = onPatch(bolusStart.addingTimeInterval(-2))
        scriptBacklog(through: cancelled, bolusRecords: [
            cancelled: (start: ownStart.addingTimeInterval(-4), amount: 1.0, delivered: 0.1)
        ])
        syncRecords()
        syncRecords()
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, cancelled, file: file, line: line)
        XCTAssertEqual(outcome(of: cancelled), "unmatched", file: file, line: line)
        XCTAssertTrue(finals(of: reports(of: .bolus).first).isEmpty, "waits for its own", file: file, line: line)

        link.notify(Self.status(storage: own))
        settle()
        link.script(CommandType.GET_RECORD, PatchBytes.bolusRecord(
            sequence: own,
            patchId: Self.patchId,
            start: ownStart,
            amount: 1.0,
            delivered: 1.0
        ))
        syncRecords()

        XCTAssertEqual(outcome(of: own), "finalized bolus \(bolusStart)", file: file, line: line)
        assertFinal(ofTheBolusOf: bolusStart, delivered: 1.0, file: file, line: line)
        XCTAssertEqual(uncertainDeliveryErrors, 0, file: file, line: line)
        XCTAssertTrue(uncertain.isEmpty, file: file, line: line)
    }

    private func makeManagerAfterABolusRanItsCourseWithTwoRecords(newest: Int) -> (
        bolusStart: Date,
        cancelled: (sequence: Int, record: (start: Date, amount: Double, delivered: Double)),
        own: (sequence: Int, record: (start: Date, amount: Double, delivered: Double))
    ) {
        let t0 = Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded(.down) + 0.5)
        let bolusStart = t0.addingTimeInterval(-10 * Self.minute)
        let scheduleStart = makeManagerWithReleasedBolus(1.0, since: bolusStart, at: t0)
        deliverFirstStatus(bolus: (completed: true, delivered: 1.0), scheduleStart: scheduleStart)
        XCTAssertNil(pumpManager.state.bolusDose)

        let ownStart = onPatch(bolusStart.addingTimeInterval(2.5))
        return (
            bolusStart,
            (newest - 1, (start: ownStart.addingTimeInterval(-4), amount: 1.0, delivered: 0.1)),
            (newest, (start: ownStart, amount: 1.0, delivered: 0.95))
        )
    }

    private func assertFinalByEstimate(ofTheBolusOf start: Date, delivered: Double, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(Set(reports(of: .bolus).map(\.startDate)), [start], file: file, line: line)
        let finals = finals(of: reports(of: .bolus).first)
        XCTAssertEqual(finals.count, 1, file: file, line: line)
        XCTAssertEqual(finals.first?.deliveredUnits ?? 0, delivered, accuracy: 0.001, file: file, line: line)
        XCTAssertTrue(pumpManager.state.awaitingRecord.allSatisfy(\.isFinalized), file: file, line: line)
        XCTAssertEqual(uncertainDeliveryErrors, 1, "told its delivery is uncertain", file: file, line: line)
        XCTAssertEqual(uncertain.map { $0.cause }, [.endNotSeen], file: file, line: line)
        XCTAssertFalse(
            delegate.alerts.contains { $0.identifier.alertIdentifier.hasPrefix("com.nightscout.medtrumkit.bolus-not-counted") },
            file: file,
            line: line
        )
    }

    @discardableResult private func makeManagerWithReleasedBolus(_ units: Double?, since start: Date, at t0: Date) -> Date {
        let scheduleStart = t0.addingTimeInterval(-Self.hour)
        let basal = Self.legacyKeys(
            of: UnfinalizedDose(basalRate: Self.scheduledRate, insulinType: .novolog, startDate: scheduleStart).rawValue
        )
        let raw = legacyState(at: t0, bolusDose: units.map { Self.releasedBolus($0, since: start) }, basalDose: basal, basalState: .active)
        makeManager(MedtrumPumpState(rawValue: (try? roundTripped(raw)) ?? raw))
        return scheduleStart
    }

    private static func releasedBolus(_ units: Double, since start: Date) -> [String: Any] {
        [
            "type": DoseType.bolus.rawValue,
            "value": units,
            "startDate": start,
            "estimatedEndDate": start.addingTimeInterval(60),
            "deliveredUnits": 0.3,
            "insulinType": InsulinType.novolog.rawValue,
            "automatic": false
        ]
    }

    private func deliverFirstStatus(bolus: (completed: Bool, delivered: Double), scheduleStart: Date) {
        link.deliverFullStatus(notification: Self.status(
            bolus: bolus,
            basal: (type: .STANDARD, start: onPatch(scheduleStart), rate: Self.scheduledRate, delivered: 0.5),
            reservoir: 120,
            storage: Self.firstStatusRecord
        ), duringReconnect: true)
        settle()
    }

    private func scriptBacklog(
        from first: Int? = nil,
        through newest: Int,
        bolusRecords: [Int: (start: Date, amount: Double, delivered: Double)]
    ) {
        let older = newest - 12
        for sequence in (first ?? newest - 19) ... newest {
            if let bolus = bolusRecords[sequence] {
                link.script(CommandType.GET_RECORD, PatchBytes.bolusRecord(
                    sequence: sequence,
                    patchId: Self.patchId,
                    start: bolus.start,
                    amount: bolus.amount,
                    delivered: bolus.delivered
                ))
            } else if sequence == older {
                link.script(CommandType.GET_RECORD, PatchBytes.bolusRecord(
                    sequence: sequence,
                    patchId: Self.patchId,
                    start: onPatch(Date.now.addingTimeInterval(-40 * Self.minute)),
                    amount: 1.0,
                    delivered: 1.0
                ))
            } else {
                link.script(CommandType.GET_RECORD, PatchBytes.otherRecord(type: 5, sequence: sequence, patchId: Self.patchId))
            }
        }
    }

    private func outcome(of sequence: Int) -> String? {
        pumpManager.recordStore.records.first { $0.id == sequence }?.outcome
    }

    private func assertFinal(ofTheBolusOf start: Date, delivered: Double, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(Set(reports(of: .bolus).map(\.startDate)), [start], file: file, line: line)
        let finals = finals(of: reports(of: .bolus).first)
        XCTAssertEqual(finals.count, 1, file: file, line: line)
        XCTAssertEqual(finals.first?.deliveredUnits ?? 0, delivered, accuracy: 0.001, file: file, line: line)
        XCTAssertTrue(pumpManager.state.awaitingRecord.allSatisfy(\.isFinalized), file: file, line: line)
        XCTAssertEqual(delegate.alerts.map(\.identifier.alertIdentifier), [], file: file, line: line)
    }

    // MARK: The released driver's state

    private func legacyState(
        at t0: Date,
        bolusDose: [String: Any]? = nil,
        basalDose: [String: Any],
        basalState: BasalState
    ) -> [String: Any] {
        let activatedAt = t0.addingTimeInterval(-24 * Self.hour)
        var raw: [String: Any] = [
            "isOnboarded": true,
            "lastSync": t0.addingTimeInterval(-3 * Self.minute),
            "insulinType": InsulinType.novolog.rawValue,
            "lowReservoirWarning": 20.0,
            "pumpSN": Data([0x01, 0x02, 0x03, 0x04]),
            "sessionToken": Data([0x05, 0x06, 0x07, 0x08]),
            "backupSessionToken": Data(),
            "patchId": Self.patchId.toData(length: 4),
            "peripheralIdentifier": UUID().uuidString,
            "patchActivatedAt": activatedAt,
            "patchGracePeriodFrom": activatedAt.addingTimeInterval(72 * Self.hour),
            "patchExpiresAt": activatedAt.addingTimeInterval(80 * Self.hour),
            "deviceType": UInt8(80),
            "swVersion": "1.80.88",
            "pumpTime": t0.addingTimeInterval(patchClockAhead),
            "pumpTimeSyncedAt": t0,
            "pumpState": PatchState.active.rawValue,
            "patchSessionEnded": false,
            "maxHourlyInsulin": 20.0,
            "maxDailyInsulin": 100.0,
            "basalSchedule": BasalSchedule(entries: [RepeatingScheduleValue(startTime: 0, value: Self.scheduledRate)]).rawValue,
            "initialReservoir": 200.0,
            "basalDose": basalDose,
            "reservoir": 120.0,
            "battery": 2.8,
            "basalState": basalState.rawValue,
            "alarmSetting": AlarmSettings.BeepOnly.rawValue,
            "expiryMode": ExpiryMode.default.rawValue,
            "notificationAfterActivation": 72 * Self.hour,
            "useSilentTones": false
        ]
        raw["bolusDose"] = bolusDose
        return raw
    }

    private static func legacyKeys(of raw: [String: Any]) -> [String: Any] {
        let kept: Set<String> = ["type", "value", "startDate", "estimatedEndDate", "deliveredUnits", "insulinType", "automatic"]
        return raw.filter { kept.contains($0.key) }
    }

    private func backlog(before t0: Date, through newest: Int, patchStart: Date) -> [[String]] {
        let at = { (minutesAgo: Double) in self.onPatch(t0.addingTimeInterval(-minutesAgo * Self.minute)) }
        let bolus = { (sequence: Int, minutesAgo: Double, amount: Double, delivered: Double) in
            PatchBytes.bolusRecord(sequence: sequence, patchId: Self.patchId, start: at(minutesAgo), amount: amount, delivered: delivered)
        }
        let basal = { (sequence: Int, type: BasalType, from: Date, to: Date, rate: Double, delivered: Double) in
            PatchBytes.basalRecord(
                sequence: sequence,
                patchId: Self.patchId,
                type: type,
                start: from,
                end: to,
                rate: rate,
                delivered: delivered
            )
        }

        let first = newest - 19
        var byNumber: [Int: [String]] = [
            first + 1: basal(first + 1, .ABSOLUTE_TEMP, at(180), at(150), 0.8, 0.4),
            first + 2: basal(first + 2, .STANDARD, at(150), at(120), Self.scheduledRate, 0.3),
            first + 3: bolus(first + 3, 110, 1.0, 1.0),
            first + 4: basal(first + 4, .ABSOLUTE_TEMP, at(100), at(70), 1.2, 0.6),
            first + 6: bolus(first + 6, 60, 0.3, 0.3),
            first + 7: bolus(first + 7, 50, 0.5, 0.25),
            first + 8: basal(first + 8, .ABSOLUTE_TEMP, at(40), at(25), 2.0, 0.5),
            first + 14: bolus(first + 14, 20, 0.15, 0.15),
            first + 17: bolus(first + 17, 15, 2.0, 2.0),
            newest: basal(newest, .STANDARD, at(25), patchStart, Self.scheduledRate, 0.15)
        ]
        for sequence in first ... newest where byNumber[sequence] == nil {
            byNumber[sequence] = PatchBytes.otherRecord(type: 5, sequence: sequence, patchId: Self.patchId)
        }
        return (first ... newest).compactMap { byNumber[$0] }
    }

    // MARK: Patch bytes

    private static func status(
        bolus: (completed: Bool, delivered: Double)? = nil,
        basal: (type: BasalType, start: Date, rate: Double, delivered: Double)? = nil,
        reservoir: Double? = nil,
        storage: Int
    ) -> String {
        var mask: UInt16 = MASK_STORAGE
        var fields = Data()
        if let bolus {
            mask |= MASK_NORMAL_BOLUS
            fields += Data([bolus.completed ? 0x81 : 0x01]) + UInt64((bolus.delivered / 0.05).rounded()).toData(length: 2)
        }
        if let basal {
            mask |= MASK_BASAL
            fields += Data([basal.type.rawValue]) + UInt64(storage).toData(length: 2) + patchId.toData(length: 2)
            let rateDelivery = UInt64((basal.delivered / 0.05).rounded()) << 12 | UInt64((basal.rate / 0.05).rounded())
            fields += basal.start.toMedtrumSeconds() + rateDelivery.toData(length: 3)
        }
        if let reservoir {
            mask |= MASK_RESERVOIR
            fields += UInt64((reservoir / 0.05).rounded()).toData(length: 2)
        }
        fields += UInt64(storage).toData(length: 2) + patchId.toData(length: 2)
        return (Data([PatchState.active.rawValue]) + UInt64(mask).toData(length: 2) + fields).hexEncodedString()
    }

    private static func patchSecond(_ date: Date) -> Date {
        Date.fromMedtrumSeconds(date.toMedtrumSeconds().toUInt64())
    }

    private func onPatch(_ date: Date) -> Date {
        Self.patchSecond(date.addingTimeInterval(patchClockAhead))
    }

    private func roundTripped(_ raw: [String: Any]) throws -> [String: Any] {
        let data = try PropertyListSerialization.data(fromPropertyList: raw, format: .binary, options: 0)
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }
}
