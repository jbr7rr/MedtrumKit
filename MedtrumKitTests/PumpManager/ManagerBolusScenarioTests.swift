import LoopKit
@testable import MedtrumKit
import XCTest

final class ManagerBolusScenarioTests: MedtrumManagerTestCase {
    func testTinyBolusEndsOnItsCompletionAndIsFinalizedByItsRecordNumber() {
        let state = activePatchState(patchId: 236, scheduledRate: 0.7, sequence: 936, reservoir: 75.35)
        let tempBasal = runningTempBasal(
            rate: 1.25,
            startedAgo: 3,
            duration: 30 * Self.minute,
            pumpStartTime: Self.patchTime(397_084_662)
        )
        state.basalDose = tempBasal
        state.basalState = .tempBasal
        alignPatchClock(state, patchTime: Self.patchTime(397_084_665))
        makeManager(state)

        link.script(CommandType.SET_BOLUS, fragments: "0f1343000000a903ec00f907ab17b300")
        XCTAssertNil(commandBolus(0.05, activationType: .automatic))
        settle()

        let running = pumpManager.state.bolusDose
        XCTAssertEqual(running?.recordSequence, 937)
        XCTAssertEqual(running?.pumpStartTime, Self.patchTime(397_084_665))
        XCTAssertEqual(pumpManager.state.currentSequenceNumber, 936, "allocated, not written: nothing to read yet")
        XCTAssertEqual(delegate.batches.count, 1)
        XCTAssertEqual(delegate.batches.first?.replacePendingEvents, false)
        let started = delegate.batches.first?.events.first?.dose
        XCTAssertEqual(started?.isMutable, true)

        guard let reporter = pumpManager.createBolusProgressReporter(reportingOn: DispatchQueue.main) else {
            XCTFail("No progress reporter for the running bolus")
            return
        }

        link.notify("202a0080010006a803ec00f607ab17191000e205")
        settle()

        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertEqual(pumpManager.state.bolusState, .noBolus)
        XCTAssertTrue(reporter.progress.isComplete)
        XCTAssertEqual(reporter.progress.deliveredUnits, 0.05, accuracy: 0.001)

        XCTAssertEqual(delegate.batches.count, 2)
        let completed = delegate.batches.last
        XCTAssertEqual(completed?.replacePendingEvents, true)
        XCTAssertEqual(completed?.events.map(\.dose?.type), [.tempBasal, .bolus])
        let awaiting = completed?.events.last?.dose
        XCTAssertEqual(awaiting?.isMutable, true, "mutable until its record")
        XCTAssertEqual(awaiting?.syncIdentifier, started?.syncIdentifier)
        XCTAssertEqual(awaiting?.deliveredUnits ?? 0, 0.05, accuracy: 0.001)
        let completedAt = awaiting?.endDate

        link.deliverFullStatus([
            "2f034401000020ee0d80010080000006a803ec2a",
            "2f03440200f607ab17193000e0052b33a817c5a8",
            "2f0344033b59a903ec00b5d602001905735c"
        ])
        settle()
        XCTAssertEqual(pumpManager.state.currentSequenceNumber, 937)

        link.script(
            CommandType.GET_RECORD,
            fragments: "33634c010000aa2c01ff9e75aef7ec00a90301a0",
            "33634c02000000f907ab1701000100000000001e",
            "33634c03000000000000000000000000a3507873",
            "33634c040a3e52"
        )
        syncRecords()

        XCTAssertEqual(link.writes.last?.encoded(sequence: 0x4C), "09634c00a903ec00e800")
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 937)

        let final = finals(of: started).last
        assertOneFinal(of: started)
        XCTAssertEqual(final?.programmedUnits ?? 0, 0.05, accuracy: 0.001)
        XCTAssertEqual(final?.deliveredUnits ?? 0, 0.05, accuracy: 0.001)
        XCTAssertEqual(final?.endDate, completedAt, "ends when its completion came")
        XCTAssertEqual(pumpManager.state.awaitingRecord.count, 0, "the host stored the final")
        XCTAssertEqual(pumpManager.recordStore.records.first?.outcome?.hasPrefix("finalized bolus"), true)
        XCTAssertEqual(delegate.errors.count, 0)
        XCTAssertTrue(uncertain.isEmpty, "nothing was uncertain")
    }

    func testBolusRecordNamedPastTheNewestToldIsReadByTheNextHeartbeat() {
        let state = activePatchState(patchId: 236, scheduledRate: 0.7, sequence: 936, reservoir: 75.35)
        state.syncedSequenceNumber = 935
        state.basalDose = runningTempBasal(rate: 1.25, startedAgo: 3, duration: 30 * Self.minute, pumpStartTime: Self.patchTime(397_084_662))
        state.basalState = .tempBasal
        alignPatchClock(state, patchTime: Self.patchTime(397_084_665))
        makeManager(state)

        link.script(CommandType.SET_BOLUS, fragments: "0f1343000000a903ec00f907ab17b300")
        XCTAssertNil(commandBolus(0.05, activationType: .automatic))
        settle()
        let started = reports(of: .bolus).first
        XCTAssertEqual(pumpManager.state.bolusDose?.recordSequence, 937)

        link.notify("202a0080010006a803ec00f607ab17191000e205")
        settle()
        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertEqual(pumpManager.state.currentSequenceNumber, 936)

        link.script(CommandType.GET_RECORD, PatchBytes.otherRecord(type: 3, sequence: 936, patchId: 236))
        syncRecords(.awaitingDoses)
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 936)
        XCTAssertTrue(finals(of: started).isEmpty)

        pumpManager.state.currentSequenceNumber = 937
        confirmRecordSequence()
        XCTAssertEqual(pumpManager.heartbeatSync(), .records)
        link.script(
            CommandType.GET_RECORD,
            fragments: "33634c010000aa2c01ff9e75aef7ec00a90301a0",
            "33634c02000000f907ab1701000100000000001e",
            "33634c03000000000000000000000000a3507873",
            "33634c040a3e52"
        )
        syncRecords(.awaitingDoses)

        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 937)
        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).first?.deliveredUnits ?? 0, 0.05, accuracy: 0.001, "from its record")
    }

    func testBolusRecordNamedPastTheNewestToldWaitsForTheCooldownAfterAFailedRead() {
        let state = activePatchState(patchId: 236, scheduledRate: 0.7, sequence: 936, reservoir: 75.35)
        state.syncedSequenceNumber = 935
        state.basalDose = runningTempBasal(rate: 1.25, startedAgo: 3, duration: 30 * Self.minute, pumpStartTime: Self.patchTime(397_084_662))
        state.basalState = .tempBasal
        alignPatchClock(state, patchTime: Self.patchTime(397_084_665))
        makeManager(state)

        link.script(CommandType.SET_BOLUS, fragments: "0f1343000000a903ec00f907ab17b300")
        XCTAssertNil(commandBolus(0.05, activationType: .automatic))
        settle()
        link.notify("202a0080010006a803ec00f607ab17191000e205")
        settle()
        XCTAssertNil(pumpManager.state.bolusDose)

        link.script(CommandType.GET_RECORD, .timeout)
        syncRecords(.awaitingDoses)
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 935)

        pumpManager.state.currentSequenceNumber = 937
        confirmRecordSequence()
        syncRecords(.awaitingDoses)

        XCTAssertEqual(link.writtenCommands.filter { $0 == CommandType.GET_RECORD }.count, 1, "throttled")
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 935)
    }

    func testBolusRecordNamedPastTheNewestToldIsReadByTheNextHeartbeatAfterACommandCutTheReadShort() {
        let state = activePatchState(patchId: 236, scheduledRate: 0.7, sequence: 936, reservoir: 75.35)
        state.syncedSequenceNumber = 934
        state.basalDose = runningTempBasal(rate: 1.25, startedAgo: 3, duration: 30 * Self.minute, pumpStartTime: Self.patchTime(397_084_662))
        state.basalState = .tempBasal
        alignPatchClock(state, patchTime: Self.patchTime(397_084_665))
        makeManager(state)

        link.script(CommandType.SET_BOLUS, fragments: "0f1343000000a903ec00f907ab17b300")
        XCTAssertNil(commandBolus(0.05, activationType: .automatic))
        settle()
        let started = reports(of: .bolus).first
        link.notify("202a0080010006a803ec00f607ab17191000e205")
        settle()
        XCTAssertNil(pumpManager.state.bolusDose)

        let updated = expectation(description: "settings updated")
        let commandHeld = DispatchSemaphore(value: 0)
        link.script(CommandType.SET_PATCH, .fragments(PatchBytes.answer(command: CommandType.SET_PATCH, body: Data()))) {
            commandHeld.wait()
        }
        link.script(CommandType.GET_RECORD, .fragments(PatchBytes.otherRecord(type: 3, sequence: 935, patchId: 236))) { [unowned self] in
            pumpManager.updatePatchSettings { _ in updated.fulfill() }
        }
        syncRecords(.awaitingDoses)
        commandHeld.signal()
        wait(for: [updated], timeout: 5)
        settle()
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 935)
        XCTAssertEqual(link.writtenCommands.filter { $0 == CommandType.GET_RECORD }.count, 1, "stopped at 936 for the command")

        pumpManager.state.currentSequenceNumber = 937
        confirmRecordSequence()
        link.script(CommandType.GET_RECORD, PatchBytes.otherRecord(type: 3, sequence: 936, patchId: 236))
        link.script(
            CommandType.GET_RECORD,
            fragments: "33634c010000aa2c01ff9e75aef7ec00a90301a0",
            "33634c02000000f907ab1701000100000000001e",
            "33634c03000000000000000000000000a3507873",
            "33634c040a3e52"
        )
        syncRecords(.awaitingDoses)

        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 937, "not held up for the cooldown")
        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).first?.deliveredUnits ?? 0, 0.05, accuracy: 0.001, "from its record")
    }

    func testHeartbeatRunTurnedAwayByACommandInFlightLeavesNoCooldown() {
        let state = activePatchState(patchId: 236, scheduledRate: 0.7, sequence: 936, reservoir: 75.35)
        state.syncedSequenceNumber = 935
        state.basalDose = runningTempBasal(rate: 1.25, startedAgo: 3, duration: 30 * Self.minute, pumpStartTime: Self.patchTime(397_084_662))
        state.basalState = .tempBasal
        alignPatchClock(state, patchTime: Self.patchTime(397_084_665))
        makeManager(state)

        link.script(CommandType.SET_BOLUS, fragments: "0f1343000000a903ec00f907ab17b300")
        XCTAssertNil(commandBolus(0.05, activationType: .automatic))
        settle()
        link.notify("202a0080010006a803ec00f607ab17191000e205")
        settle()
        XCTAssertNil(pumpManager.state.bolusDose)

        let updated = expectation(description: "settings updated")
        link.script(CommandType.SET_PATCH, .fragments(PatchBytes.answer(command: CommandType.SET_PATCH, body: Data()))) { [unowned self] in
            RecordSyncer.syncRecords(pumpManager: pumpManager, trigger: .awaitingDoses)
        }
        pumpManager.updatePatchSettings { _ in updated.fulfill() }
        wait(for: [updated], timeout: 5)
        settle()
        XCTAssertEqual(link.writtenCommands.filter { $0 == CommandType.GET_RECORD }.count, 0, "turned away")

        link.script(CommandType.GET_RECORD, PatchBytes.otherRecord(type: 3, sequence: 936, patchId: 236))
        syncRecords(.awaitingDoses)

        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 936, "not held up for the cooldown")
    }

    func testTinyBolusCompletedBeforeItsAnswerEndsOnThatCompletion() throws {
        runTinyBolusSetup()

        let completedBy = Locked<Date?>(nil)
        link.script(CommandType.SET_BOLUS, .fragments(["0f1343000000a903ec00f907ab17b300"])) { [unowned self] in
            link.notify(Self.completion(delivered: 1, record: 937))
            completedBy.value = Date.now
        }
        XCTAssertNil(commandBolus(0.05, activationType: .automatic))
        settle()

        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertEqual(pumpManager.state.bolusState, .noBolus)
        XCTAssertEqual(pumpManager.state.currentSequenceNumber, 937)
        XCTAssertEqual(delegate.batches.count, 2)
        let started = delegate.batches.first?.events.first?.dose
        let awaiting = try XCTUnwrap(delegate.batches.last?.events.last?.dose)
        XCTAssertEqual(awaiting.syncIdentifier, started?.syncIdentifier)
        XCTAssertEqual(awaiting.isMutable, true, "mutable until its record")
        XCTAssertEqual(awaiting.deliveredUnits ?? 0, 0.05, accuracy: 0.001)
        XCTAssertLessThanOrEqual(awaiting.endDate, try XCTUnwrap(completedBy.value), "ends when its completion came")

        advanceClock(by: 5 * Self.minute)
        deliverTinyBolusFullStatus()
        XCTAssertEqual(delegate.errors.count, 0, "warned of uncertain delivery")
    }

    func testTinyBolusCompletedBeforeItsAnswerWithoutItsRecordEndsOnThatCompletion() throws {
        runTinyBolusSetup()

        link.script(CommandType.SET_BOLUS, .fragments(["0f1343000000a903ec00f907ab17b300"])) { [unowned self] in
            link.notify("202a0080010006a803ec00f607ab17191000e205")
        }
        XCTAssertNil(commandBolus(0.05, activationType: .automatic))
        settle()

        XCTAssertNil(pumpManager.state.bolusDose)
        let awaiting = try XCTUnwrap(delegate.batches.last?.events.last?.dose)
        XCTAssertEqual(awaiting.deliveredUnits ?? 0, 0.05, accuracy: 0.001)

        advanceClock(by: 5 * Self.minute)
        deliverTinyBolusFullStatus()
        XCTAssertEqual(delegate.errors.count, 0, "warned of uncertain delivery")
    }

    func testCompletionBeforeTheAnswerNamingAnotherRecordLeavesTheBolusRunning() {
        runTinyBolusSetup()

        link.script(CommandType.SET_BOLUS, .fragments(["0f1343000000a903ec00f907ab17b300"])) { [unowned self] in
            link.notify(Self.completion(delivered: 1, record: 938))
        }
        XCTAssertNil(commandBolus(0.05, activationType: .automatic))
        settle()

        XCTAssertEqual(pumpManager.state.bolusDose?.recordSequence, 937)
        XCTAssertEqual(pumpManager.state.bolusState, .inProgress)
        XCTAssertEqual(delegate.batches.count, 1)
    }

    func testCompletionOfTheCancelledBolusBeforeTheNextOnesAnswerRaisesTheCancelledOne() throws {
        let running = try cancelBolusAtOneStep()

        link.script(CommandType.SET_BOLUS, .fragments(["0f1343000000a903ec00f907ab17b300"])) { [unowned self] in
            link.notify(Self.completion(delivered: 4, record: 490))
        }
        XCTAssertNil(commandBolus(0.05, activationType: .automatic))
        settle()

        XCTAssertEqual(pumpManager.state.bolusDose?.recordSequence, 937, "the next runs on")
        let cancelled = try XCTUnwrap(pumpManager.state.awaitingRecord.first { $0.startDate == running?.startDate })
        XCTAssertEqual(cancelled.deliveredUnits, 0.2, accuracy: 0.001, "raised by its completion")
    }

    func testCompletionWithoutItsRecordBeforeTheNextOnesAnswerIsLeftToTheCancelledOne() throws {
        let running = try cancelBolusAtOneStep()

        link.script(CommandType.SET_BOLUS, .fragments(["0f1343000000a903ec00f907ab17b300"])) { [unowned self] in
            link.notify("2002008004000000")
        }
        XCTAssertNil(commandBolus(0.05, activationType: .automatic))
        settle()

        XCTAssertEqual(pumpManager.state.bolusDose?.recordSequence, 937, "the next runs on")
        let cancelled = try XCTUnwrap(pumpManager.state.awaitingRecord.first { $0.startDate == running?.startDate })
        XCTAssertEqual(cancelled.deliveredUnits, 0.2, accuracy: 0.001, "raised by its completion")
    }

    func testCompletionHandledAsTheBolusIsRegisteredEndsIt() throws {
        runTinyBolusSetup()

        link.script(CommandType.SET_BOLUS, fragments: "0f1343000000a903ec00f907ab17b300")
        XCTAssertNil(commandBolus(0.05, activationType: .automatic))
        XCTAssertNotNil(pumpManager.state.bolusDose)

        pumpManager.noteCompletionWithNoBolusRunning(
            delivered: 0.05,
            record: 937,
            receivedAt: Date.now,
            receivedUptime: pumpManager.uptime()
        )
        settle()

        XCTAssertNil(pumpManager.state.bolusDose)
        let awaiting = try XCTUnwrap(delegate.batches.last?.events.last?.dose)
        XCTAssertEqual(awaiting.deliveredUnits ?? 0, 0.05, accuracy: 0.001)
    }

    func testCompletionBeforeTheAnswerOfMoreThanTheBolusLeavesItRunning() {
        runTinyBolusSetup()

        link.script(CommandType.SET_BOLUS, .fragments(["0f1343000000a903ec00f907ab17b300"])) { [unowned self] in
            link.notify("2002008004000000")
        }
        XCTAssertNil(commandBolus(0.05, activationType: .automatic))
        settle()

        XCTAssertEqual(pumpManager.state.bolusDose?.recordSequence, 937)
        XCTAssertEqual(delegate.batches.count, 1)
    }

    func testCompletionNamingARecordBeforeTheNextOnesAnswerIsLeftToACancelledUnansweredOne() throws {
        runTinyBolusSetup()
        let cancelled = UnfinalizedDose(
            units: 1,
            duration: 40,
            activationType: .manualNoRecommendation,
            insulinType: nil,
            confirmation: .uncertain,
            startDate: Date.now.addingTimeInterval(-30)
        )
        cancelled.finish(.cancelled, deliveredUnits: 0, endedAt: Date.now.addingTimeInterval(-10))
        pumpManager.state.mutateAwaitingRecord { $0.append(cancelled) }

        link.script(CommandType.SET_BOLUS, .fragments(["0f1343000000a903ec00f907ab17b300"])) { [unowned self] in
            link.notify(Self.completion(delivered: 1, record: 937))
        }
        XCTAssertNil(commandBolus(0.05, activationType: .automatic))
        settle()

        XCTAssertEqual(pumpManager.state.bolusDose?.recordSequence, 937, "the next runs on")
        XCTAssertEqual(cancelled.deliveredUnits, 0.05, accuracy: 0.001, "raised by its completion")
    }

    func testUnansweredBolusCompletedBeforeTheCommandTimedOutIsStillUncertain() {
        runTinyBolusSetup()

        link.script(CommandType.SET_BOLUS, .timeout) { [unowned self] in
            link.notify(Self.completion(delivered: 1, record: 937))
        }
        guard case .uncertainDelivery? = commandBolus(0.05, activationType: .automatic) else {
            XCTFail("Not uncertain")
            return
        }
        settle()

        XCTAssertNotNil(pumpManager.state.bolusDose)
        XCTAssertTrue(pumpManager.state.deliveryIsUncertain)
        XCTAssertEqual(delegate.batches.count, 1)
        XCTAssertEqual(delegate.errors.count, 1, "warned of uncertain delivery")
    }

    func testCompletionKeptButReceivedBeforeTheBolusWentOutRaisesTheCancelledOne() throws {
        let running = try cancelBolusAtOneStep()
        let before = (at: Date.now.addingTimeInterval(-1), uptime: pumpManager.uptime() - 1)

        link.script(CommandType.SET_BOLUS, .fragments(["0f1343000000a903ec00f907ab17b300"])) { [unowned self] in
            pumpManager.noteCompletionWithNoBolusRunning(
                delivered: 0.2,
                record: 937,
                receivedAt: before.at,
                receivedUptime: before.uptime
            )
        }
        XCTAssertNil(commandBolus(0.05, activationType: .automatic))
        settle()

        XCTAssertEqual(pumpManager.state.bolusDose?.recordSequence, 937, "the next runs on")
        let cancelled = try XCTUnwrap(pumpManager.state.awaitingRecord.first { $0.startDate == running?.startDate })
        XCTAssertEqual(cancelled.deliveredUnits, 0.2, accuracy: 0.001, "raised by its completion")
    }

    func testBolusEndedUnseenIsShownUncertainUntilItsRecordSettlesIt() {
        runTinyBolusSetup()
        link.script(CommandType.SET_BOLUS, fragments: "0f1343000000a903ec00f907ab17b300")
        XCTAssertNil(commandBolus(0.05, activationType: .automatic))
        XCTAssertTrue(uncertain.isEmpty)

        advanceClock(by: 5 * Self.minute)
        link.deliverFullStatus(notification: "200200800100", duringReconnect: false)
        settle()
        link.notify("200001" + "a903ec00")
        settle()

        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertEqual(uncertain.map(\.kind), [.bolus])
        XCTAssertEqual(uncertain.first?.cause, .endNotSeen)
        XCTAssertEqual(uncertain.first?.phase, .countedInFull)

        link.script(
            CommandType.GET_RECORD,
            fragments: "33634c010000aa2c01ff9e75aef7ec00a90301a0",
            "33634c02000000f907ab1701000100000000001e",
            "33634c03000000000000000000000000a3507873",
            "33634c040a3e52"
        )
        syncRecords()

        XCTAssertEqual(uncertain.first?.phase, .settled(.byRecord))
        XCTAssertEqual(uncertain.first?.delivered ?? 0, 0.05, accuracy: 0.001)
        XCTAssertEqual(uncertain.first?.record, 937)
    }

    func testUnansweredBolusCancelledAfterItsProgressIsShownCountedAsReported() {
        let state = activePatchState(patchId: 236, scheduledRate: 0.7, sequence: 489, reservoir: 119.9)
        state.basalDose = runningTempBasal(rate: 0.65, startedAgo: 10 * Self.minute, duration: 30 * Self.minute)
        state.basalState = .tempBasal
        makeManager(state)

        link.script(CommandType.SET_BOLUS, .timeout)
        guard case .uncertainDelivery? = commandBolus(1.0) else {
            XCTFail("Not uncertain")
            return
        }
        XCTAssertEqual(uncertain.first?.phase, .countedInFull)

        link.notify("2022100002005c090000000000")
        link.script(CommandType.CANCEL_BOLUS, fragments: "0714040000004800")
        guard case .success? = commandCancelBolus() else {
            XCTFail("Cancel failed")
            return
        }
        settle()

        XCTAssertEqual(uncertain.map(\.cause), [.unanswered])
        XCTAssertEqual(uncertain.first?.phase, .countedAs(0.1))
    }

    func testCancelledUnansweredBolusIsCountedAsItsOwnCompletionSays() {
        startUnansweredBolus()
        let started = delegate.batches.first?.events.first?.dose

        link.script(CommandType.CANCEL_BOLUS, fragments: "0714040000004800")
        guard case .success? = commandCancelBolus() else {
            XCTFail("Cancel failed")
            return
        }
        settle()
        XCTAssertNil(reports(of: .bolus).last?.deliveredUnits, "counted in full")
        XCTAssertEqual(uncertain.first?.phase, .countedInFull)

        link.notify(Self.completion(delivered: 2, record: 824, patch: "f700"))
        settle()

        let awaiting = reports(of: .bolus).last
        XCTAssertEqual(awaiting?.syncIdentifier, started?.syncIdentifier)
        XCTAssertEqual(awaiting?.isMutable, true, "mutable until its record")
        XCTAssertEqual(awaiting?.deliveredUnits ?? 0, 0.1, accuracy: 0.001)
        XCTAssertEqual(uncertain.map(\.cause), [.unanswered])
        XCTAssertEqual(uncertain.first?.phase, .countedAs(0.1))
        XCTAssertEqual(delegate.errors.count, 1, "warned once")

        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 824, patchId: 247, start: pumpManager.state.pumpTime, amount: 0.3, delivered: 0.1)
        )
        syncRecords()
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 0.1, accuracy: 0.001)
        XCTAssertEqual(uncertain.first?.phase, .settled(.byRecord))
        XCTAssertEqual(delegate.alerts.count, 0)
    }

    func testCancelledUnansweredBolusIsCountedInFullWithACompletionNotProvablyItsOwn() {
        startUnansweredBolus()

        link.script(CommandType.CANCEL_BOLUS, fragments: "0714040000004800")
        guard case .success? = commandCancelBolus() else {
            XCTFail("Cancel failed")
            return
        }
        settle()

        link.notify(Self.completion(delivered: 2, record: 823, patch: "f700"))
        settle()

        XCTAssertEqual(pumpManager.state.awaitingRecord.first?.deliveredUnits ?? 0, 0.1, accuracy: 0.001, "raised")
        XCTAssertNil(reports(of: .bolus).last?.deliveredUnits, "counted in full")
        XCTAssertEqual(uncertain.first?.phase, .countedInFull)
    }

    func testAnsweredBolusWhoseCompletionWasLostEndsOnTheFullStatusNamingItsRecord() {
        runTinyBolusSetup()
        link.script(CommandType.SET_BOLUS, fragments: "0f1343000000a903ec00f907ab17b300")
        XCTAssertNil(commandBolus(0.05, activationType: .automatic))
        let started = delegate.batches.first?.events.first?.dose
        XCTAssertEqual(pumpManager.state.bolusState, .inProgress)

        advanceClock(by: 30)
        link.deliverFullStatus([
            "2f034401000020ee0d80010080000006a803ec2a",
            "2f03440200f607ab17193000e0052b33a817c5a8",
            "2f0344033b59a903ec00b5d602001905735c"
        ], duringReconnect: true)
        settle()

        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertEqual(pumpManager.state.bolusState, .noBolus)
        let awaiting = reports(of: .bolus).last
        XCTAssertEqual(awaiting?.syncIdentifier, started?.syncIdentifier)
        XCTAssertEqual(awaiting?.isMutable, true, "mutable until its record")
        XCTAssertEqual(awaiting?.deliveredUnits ?? 0, 0.05, accuracy: 0.001)
        XCTAssertEqual(delegate.errors.count, 0)
        XCTAssertTrue(uncertain.isEmpty)

        link.script(
            CommandType.GET_RECORD,
            fragments: "33634c010000aa2c01ff9e75aef7ec00a90301a0",
            "33634c02000000f907ab1701000100000000001e",
            "33634c03000000000000000000000000a3507873",
            "33634c040a3e52"
        )
        syncRecords()
        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 0.05, accuracy: 0.001)
    }

    func testFullStatusRepeatingTheLastCompletionBeforeTheBolussRecordIsWrittenLeavesItRunning() {
        runTinyBolusSetup()
        link.script(CommandType.SET_BOLUS, fragments: "0f1343000000a903ec00f907ab17b300")
        XCTAssertNil(commandBolus(0.05, activationType: .automatic))

        link.deliverFullStatus(notification: "200201" + "800100" + "a803ec00", duringReconnect: false)
        settle()

        XCTAssertNotNil(pumpManager.state.bolusDose)
        XCTAssertEqual(pumpManager.state.bolusState, .inProgress)
    }

    func testBolusRunningAsTheDeactivationIsForcedIsShownSettledInFull() {
        runTinyBolusSetup()
        link.script(CommandType.SET_BOLUS, fragments: "0f1343000000a903ec00f907ab17b300")
        XCTAssertNil(commandBolus(0.05, activationType: .automatic))
        let started = reports(of: .bolus).first
        XCTAssertEqual(pumpManager.state.bolusDose?.deliveredUnits ?? -1, 0, accuracy: 0.001)

        pumpManager.forceDeactivatePatch()
        settle()

        XCTAssertEqual(assertOneFinal(of: started)?.deliveredUnits ?? 0, 0.05, accuracy: 0.001, "in full")
        XCTAssertEqual(uncertain.map(\.cause), [.patchDeactivated])
        XCTAssertEqual(uncertain.first?.phase, .settled(.byEstimate))
        XCTAssertEqual(uncertain.first?.delivered ?? 0, 0.05, accuracy: 0.001)
    }

    func testUncertainDeliveriesLeftUnsettledAreSettledAsTheStateIsReadBack() throws {
        runTinyBolusSetup()
        let finalized = UnfinalizedDose(units: 1, duration: 40, activationType: .automatic, insulinType: nil, startDate: Date.now.addingTimeInterval(-600))
        finalized.noteCommand(sentAt: finalized.startDate, uptime: nil, sequence: 936)
        let gone = UnfinalizedDose(units: 2, duration: 80, activationType: .automatic, insulinType: nil, startDate: Date.now.addingTimeInterval(-300))
        gone.noteCommand(sentAt: gone.startDate, uptime: nil, sequence: 936)
        pumpManager.withDoseReportLock {
            pumpManager.noteUncertainDelivery(.bolus, .endNotSeen, of: finalized)
            pumpManager.noteUncertainDelivery(.bolus, .unanswered, of: gone)
        }

        finalized.finish(.completionNotSeen, endedAt: nil)
        XCTAssertTrue(finalized.finalize(deliveredUnits: 0.5, endDate: nil))
        pumpManager.state.mutateAwaitingRecord { $0.append(finalized) }
        XCTAssertEqual(uncertain.map(\.phase), [.countedInFull, .countedInFull])

        let readBack = MedtrumPumpState(rawValue: pumpManager.state.rawValue)
        let phases = readBack.uncertainDeliveries.map(readBack.phase(of:))
        XCTAssertEqual(phases, [.settled(.final), .settled(.untracked)])
        XCTAssertEqual(readBack.uncertainDeliveries.first?.delivered ?? 0, 0.5, accuracy: 0.001)

        let late = UnfinalizedDose(units: 3, duration: 120, activationType: .automatic, insulinType: nil, startDate: Date.now)
        late.finish(.completionNotSeen, endedAt: nil)
        XCTAssertTrue(late.finalize(deliveredUnits: 3, endDate: nil))
        pumpManager.withDoseReportLock {
            pumpManager.noteUncertainDelivery(.bolus, .endNotSeen, of: late)
        }
        XCTAssertEqual(uncertain.count, 2, "a final dose is not noted: nothing would settle it")
    }

    func testUncertainDeliveriesAreSavedClearedAndCapped() {
        runTinyBolusSetup()
        let settled = UnfinalizedDose(
            units: 1,
            duration: 40,
            activationType: .automatic,
            insulinType: nil,
            startDate: Date.now.addingTimeInterval(-600)
        )
        settled.noteCommand(sentAt: settled.startDate, uptime: nil, sequence: 936)
        let pending = UnfinalizedDose(
            units: 2,
            duration: 80,
            activationType: .automatic,
            insulinType: nil,
            startDate: Date.now.addingTimeInterval(-60)
        )
        pending.noteCommand(sentAt: pending.startDate, uptime: nil, sequence: 936)
        pumpManager.withDoseReportLock {
            pumpManager.noteUncertainDelivery(.bolus, .endNotSeen, of: settled)
            pumpManager.noteUncertainDelivery(.bolus, .unanswered, of: pending)
            pumpManager.noteUncertainDelivery(.bolus, .endNotSeen, of: pending)
        }
        XCTAssertEqual(uncertain.map(\.cause), [.endNotSeen, .unanswered], "once per dose, the first cause")
        pumpManager.state.mutateAwaitingRecord { $0.append(pending) }

        settled.finish(.completionNotSeen, endedAt: nil)
        pumpManager.state.mutateAwaitingRecord { $0.append(settled) }
        advanceClock(by: MedtrumPumpManager.awaitingRecordMaximumWait + Self.minute)
        pumpManager.finalizeOverdueAwaitingDoses()
        XCTAssertEqual(uncertain.first?.phase, .settled(.byEstimate))
        XCTAssertEqual(uncertain.first?.delivered ?? 0, 1, accuracy: 0.001, "counted in full")

        let readBack = MedtrumPumpState(rawValue: pumpManager.state.rawValue)
        XCTAssertEqual(readBack.uncertainDeliveries, pumpManager.state.uncertainDeliveries)

        pumpManager.clearSettledUncertainDeliveries()
        XCTAssertEqual(uncertain.map(\.phase), [.countedInFull])

        for index in 0 ..< MedtrumPumpManager.uncertainDeliveriesKept + 5 {
            let dose = UnfinalizedDose(
                units: 1,
                duration: 40,
                activationType: .automatic,
                insulinType: nil,
                startDate: Date.now.addingTimeInterval(TimeInterval(index * 60))
            )
            pumpManager.withDoseReportLock {
                pumpManager.noteUncertainDelivery(.bolus, .endNotSeen, of: dose)
            }
        }
        XCTAssertEqual(uncertain.count, MedtrumPumpManager.uncertainDeliveriesKept)
        XCTAssertFalse(
            pumpManager.state.uncertainDeliveries.contains { abs($0.sentAt.timeIntervalSince(pending.startDate)) < 1 },
            "none settled: the oldest went"
        )
    }

    private func runTinyBolusSetup() {
        let state = activePatchState(patchId: 236, scheduledRate: 0.7, sequence: 936, reservoir: 75.35)
        state.basalDose = runningTempBasal(
            rate: 1.25,
            startedAgo: 3,
            duration: 30 * Self.minute,
            pumpStartTime: Self.patchTime(397_084_662)
        )
        state.basalState = .tempBasal
        alignPatchClock(state, patchTime: Self.patchTime(397_084_665))
        makeManager(state)
    }

    private func deliverTinyBolusFullStatus() {
        link.deliverFullStatus([
            "2f034401000020ee0d80010080000006a803ec2a",
            "2f03440200f607ab17193000e0052b33a817c5a8",
            "2f0344033b59a903ec00b5d602001905735c"
        ])
        settle()
    }

    private func cancelBolusAtOneStep() throws -> DoseEntry? {
        let state = activePatchState(patchId: 236, scheduledRate: 0.7, sequence: 489, reservoir: 119.9)
        state.basalDose = runningTempBasal(rate: 0.65, startedAgo: 10 * Self.minute, duration: 30 * Self.minute)
        state.basalState = .tempBasal
        makeManager(state)

        link.script(CommandType.SET_BOLUS, fragments: "0f1303000000ea01ec0059afa9174700")
        XCTAssertNil(commandBolus(1.0))
        link.notify("2022100002005c090000000000")
        link.script(CommandType.CANCEL_BOLUS, fragments: "0714040000004800")
        guard case .success? = commandCancelBolus() else {
            XCTFail("Cancel failed")
            return nil
        }
        settle()

        let running = delegate.batches.first?.events.first?.dose
        let cancelled = try XCTUnwrap(pumpManager.state.awaitingRecord.first { $0.startDate == running?.startDate })
        XCTAssertEqual(cancelled.deliveredUnits, 0.1, accuracy: 0.001)
        return running
    }

    static func completion(delivered: UInt8, record: Int, patch: String = "ec00") -> String {
        "200211" + "80" + String(format: "%02x", delivered) + "00" +
            String(format: "%02x%02x", record & 0xFF, record >> 8) + patch + "0000000000"
    }

    func testBolusProgressesCompletesAndIsFinalizedByItsRecord() {
        let state = activePatchState(patchId: 236, scheduledRate: 0.6, sequence: 122, reservoir: 168.6)
        let tempBasal = runningTempBasal(rate: 2.5, startedAgo: 10 * Self.minute, duration: 2 * Self.hour)
        state.basalDose = tempBasal
        state.basalState = .tempBasal
        makeManager(state)

        link.script(CommandType.SET_BOLUS, fragments: "0f13280000007b00ec009786a8178900")

        XCTAssertNil(commandBolus(2.0))
        settle()

        XCTAssertEqual(link.writtenCommands, [CommandType.SET_BOLUS])
        XCTAssertEqual(link.writes.first?.encoded(sequence: 0x28), "09132800012800002800")

        XCTAssertEqual(delegate.batches.count, 1)
        let started = delegate.batches.first
        XCTAssertEqual(started?.replacePendingEvents, false)
        XCTAssertEqual(started?.events.count, 1)

        let running = started?.events.first?.dose
        XCTAssertEqual(running?.type, .bolus)
        XCTAssertEqual(running?.isMutable, true)
        XCTAssertEqual(running?.programmedUnits ?? 0, 2.0, accuracy: 0.001)
        XCTAssertNil(running?.deliveredUnits)

        XCTAssertEqual(pumpManager.state.bolusState, .inProgress)
        guard case .inProgress? = delegate.statusUpdates.last?.status.bolusState else {
            XCTFail("Status does not show the bolus: \(String(describing: delegate.statusUpdates.last?.status.bolusState))")
            return
        }

        XCTAssertEqual(pumpManager.state.bolusDose?.recordSequence, 123)
        XCTAssertEqual(pumpManager.state.bolusDose?.pumpStartTime, Date.fromMedtrumSeconds(0x17A8_8697))
        XCTAssertEqual(pumpManager.state.currentSequenceNumber, 122)

        guard let reporter = pumpManager.createBolusProgressReporter(reportingOn: DispatchQueue.main) else {
            XCTFail("No progress reporter for the running bolus")
            return
        }

        link.notify("2022100002002a0d0000000000")
        link.notify("202210000400280d0000000000")
        link.notify("202210001400180d0000000000")
        link.notify("202210002600060d0000000000")
        settle()

        XCTAssertEqual(delegate.batches.count, 1, "progress is not reported to the host")
        XCTAssertEqual(pumpManager.state.bolusDose?.deliveredUnits ?? 0, 1.9, accuracy: 0.001)
        XCTAssertEqual(pumpManager.state.reservoir, 166.7, accuracy: 0.001)
        XCTAssertEqual(reporter.progress.deliveredUnits, 1.9, accuracy: 0.001)
        XCTAssertFalse(reporter.progress.isComplete)

        link.notify("202211802800040d7b00ec000000000000")
        settle()

        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertEqual(pumpManager.state.bolusState, .noBolus)
        XCTAssertEqual(pumpManager.state.currentSequenceNumber, 123)
        XCTAssertTrue(reporter.progress.isComplete)
        XCTAssertEqual(reporter.progress.deliveredUnits, 2.0, accuracy: 0.001)
        guard case .noBolus? = delegate.statusUpdates.last?.status.bolusState else {
            XCTFail("Status still shows a bolus")
            return
        }

        XCTAssertEqual(delegate.batches.count, 2)
        let completed = delegate.batches.last
        XCTAssertEqual(completed?.replacePendingEvents, true)
        XCTAssertEqual(completed?.events.map(\.dose?.type), [.tempBasal, .bolus])

        let stillRunning = completed?.events.first?.dose
        XCTAssertEqual(stillRunning?.isMutable, true)
        XCTAssertEqual(stillRunning?.startDate, tempBasal.startDate)
        XCTAssertEqual(stillRunning?.unitsPerHour ?? 0, 2.5, accuracy: 0.001)

        let awaiting = completed?.events.last?.dose
        XCTAssertEqual(awaiting?.isMutable, true)
        XCTAssertEqual(awaiting?.syncIdentifier, running?.syncIdentifier)
        XCTAssertEqual(awaiting?.deliveredUnits ?? 0, 2.0, accuracy: 0.001)
        XCTAssertLessThanOrEqual(awaiting?.endDate ?? .distantFuture, Date.now)

        XCTAssertEqual(delegate.reservoirReads.count, 1)
        XCTAssertEqual(delegate.reservoirReads.last?.units ?? 0, 166.6, accuracy: 0.001)

        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 123, patchId: 236, start: Date.fromMedtrumSeconds(0x17A8_8697), amount: 2.0, delivered: 2.0)
        )
        syncRecords()

        assertOneFinal(of: running)
        let final = finals(of: running).last
        XCTAssertEqual(final?.startDate, running?.startDate)
        XCTAssertEqual(final?.programmedUnits ?? 0, 2.0, accuracy: 0.001)
        XCTAssertEqual(final?.deliveredUnits ?? 0, 2.0, accuracy: 0.001)
        XCTAssertEqual(final?.endDate, awaiting?.endDate)
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 123)
        XCTAssertEqual(delegate.errors.count, 0)
    }

    func testCancelledBolusIsRaisedByItsCompletionAndFinalizedWithoutItsRecord() {
        let state = activePatchState(patchId: 236, scheduledRate: 0.7, sequence: 489, reservoir: 119.9)
        state.basalDose = runningTempBasal(rate: 0.65, startedAgo: 10 * Self.minute, duration: 30 * Self.minute)
        state.basalState = .tempBasal
        makeManager(state)

        link.script(CommandType.SET_BOLUS, fragments: "0f1303000000ea01ec0059afa9174700")
        XCTAssertNil(commandBolus(1.0))
        XCTAssertEqual(pumpManager.state.bolusDose?.recordSequence, 490)

        link.notify("2022100002005c090000000000")

        link.script(CommandType.CANCEL_BOLUS, fragments: "0714040000004800")
        let cancel = commandCancelBolus()
        guard case let .success(returned)? = cancel else {
            XCTFail("Cancel failed: \(String(describing: cancel))")
            return
        }
        XCTAssertNil(returned, "the cancelled dose goes to the host as an event, not as the result")
        settle()

        XCTAssertEqual(link.writtenCommands, [CommandType.SET_BOLUS, CommandType.CANCEL_BOLUS])
        XCTAssertEqual(link.writes.last?.encoded(sequence: 0x04), "0614040001f300")

        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertNil(pumpManager.state.cancelingBolusSince)
        XCTAssertEqual(pumpManager.state.bolusState, .noBolus)

        XCTAssertEqual(delegate.batches.count, 2)
        let running = delegate.batches.first?.events.first?.dose
        let cancelled = delegate.batches.last
        XCTAssertEqual(cancelled?.replacePendingEvents, true)
        XCTAssertEqual(cancelled?.events.map(\.dose?.type), [.tempBasal, .bolus])

        let awaiting = cancelled?.events.last?.dose
        XCTAssertEqual(awaiting?.isMutable, true)
        XCTAssertEqual(awaiting?.syncIdentifier, running?.syncIdentifier)
        XCTAssertEqual(awaiting?.deliveredUnits ?? 0, 0.1, accuracy: 0.001)

        link.notify("2022100004005a090000000000")
        settle()
        XCTAssertEqual(delegate.batches.count, 2)

        link.notify("200211a00400ea01ec000000000000")
        settle()

        XCTAssertEqual(pumpManager.state.currentSequenceNumber, 490)
        XCTAssertEqual(delegate.batches.count, 3)
        let raised = delegate.batches.last?.events.first { $0.raw == delegate.batches.first?.events.first?.raw }?.dose
        XCTAssertEqual(raised?.isMutable, true)
        XCTAssertEqual(raised?.deliveredUnits ?? 0, 0.2, accuracy: 0.001)

        let garbled = FakeMedtrumLink.Answer.garbled(
            PatchBytes.bolusRecord(sequence: 490, patchId: 236, start: Date.fromMedtrumSeconds(0x17A9_AF59), amount: 1, delivered: 0.2)
        )
        link.script(CommandType.GET_RECORD, garbled)
        link.script(CommandType.GET_RECORD, garbled)
        syncRecords()

        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 490)
        XCTAssertEqual(finals(of: running).count, 0, "not 15 min yet")

        advanceClock(by: 15 * Self.minute)
        syncRecords()

        assertOneFinal(of: running)
        let final = finals(of: running).last
        XCTAssertEqual(final?.programmedUnits ?? 0, 1.0, accuracy: 0.001)
        XCTAssertEqual(final?.deliveredUnits ?? 0, 0.2, accuracy: 0.001)
        XCTAssertEqual(delegate.errors.count, 0)
        XCTAssertEqual(delegate.alerts.count, 0)
    }

    func testCancelledBolusCompletionOfZeroIsLogged() {
        let state = activePatchState(patchId: 236, scheduledRate: 0.7, sequence: 489, reservoir: 119.9)
        state.basalDose = runningTempBasal(rate: 0.65, startedAgo: 10 * Self.minute, duration: 30 * Self.minute)
        state.basalState = .tempBasal
        makeManager(state)
        MedtrumLogger.pumpManager = pumpManager
        defer { MedtrumLogger.pumpManager = nil }

        link.script(CommandType.SET_BOLUS, fragments: "0f1303000000ea01ec0059afa9174700")
        XCTAssertNil(commandBolus(1.0))
        link.script(CommandType.CANCEL_BOLUS, fragments: "0714040000004800")
        guard case .success? = commandCancelBolus() else {
            XCTFail("Cancel failed")
            return
        }
        settle()
        XCTAssertEqual(delegate.batches.count, 2)

        link.notify("200211a00000ea01ec000000000000")
        settle()

        XCTAssertEqual(delegate.batches.count, 2, "nothing raised")
        XCTAssertTrue(delegate.logEntries.contains { entry in
            entry.message.contains("Completion of 0.0 U after the cancel of the bolus of") &&
                entry.message.contains("record #490: keeping its 0.0 U")
        })
    }

    func testUnansweredBolusThePatchNeverRanIsFinalizedAtZero() {
        startUnansweredBolus()

        link.deliverFullStatus([
            "2f030101000020ee0d800200800000063703f76a",
            "2f03010200ca31cc172f00009f092493c917d574",
            "2f030103ab563703f700c3a102009c08ac8b"
        ], duringReconnect: true)
        settle()

        XCTAssertNotNil(pumpManager.state.bolusDose, "a full status never confirms nor ends it before its deadline")
        XCTAssertEqual(pumpManager.state.bolusDose?.deliveredUnits ?? -1, 0, accuracy: 0.001)
        XCTAssertTrue(pumpManager.status.deliveryIsUncertain)
        XCTAssertEqual(uncertain.map(\.kind), [.bolus])
        XCTAssertEqual(uncertain.first?.cause, .unanswered)
        XCTAssertEqual(uncertain.first?.phase, .countedInFull)

        advanceClock(by: 173)
        link.deliverFullStatus([
            "2f030301000020ee0d800200800000063703f7ab",
            "2f03030200ca31cc172f20009d092493c917d076",
            "2f030303ab563703f7005ea202009a0827bb"
        ])
        settle()

        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertFalse(pumpManager.status.deliveryIsUncertain)
        XCTAssertEqual(delegate.statusUpdates.last?.status.deliveryIsUncertain, false)
        let ended = delegate.batches.last?.events.last?.dose
        XCTAssertEqual(ended?.type, .bolus)
        XCTAssertEqual(ended?.isMutable, true)
        XCTAssertNil(ended?.deliveredUnits, "counted in full until its record")

        for fragments in [
            ["2f030101000020ee0d800200800000063703f76a", "2f03010200ca31cc172f40009b092493c917d087", "2f0301038b563703f700aaa2020098089963"],
            ["2f030101000020ee0d800200800000063703f76a", "2f03010200ca31cc172f40009b092493c917da33", "2f030103bb563703f700cda202009808b617"]
        ] {
            link.deliverFullStatus(fragments, duringReconnect: true)
        }
        settle()

        XCTAssertEqual(pumpManager.state.currentSequenceNumber, 823, "no record was allocated")
        XCTAssertEqual(delegate.errors.count, 1, "warned once, when the command went unanswered")
        XCTAssertEqual(delegate.alerts.count, 0)

        advanceClock(by: 15 * Self.minute)
        syncRecords()

        let started = delegate.batches.first?.events.first?.dose
        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(delegate.alerts.count, 0)
        XCTAssertEqual(delegate.errors.count, 1)
        XCTAssertFalse(pumpManager.status.deliveryIsUncertain)
        XCTAssertEqual(uncertain.count, 1)
        XCTAssertEqual(uncertain.first?.phase, .settled(.neverRan))
        XCTAssertEqual(uncertain.first?.delivered, 0)
    }

    func testUnansweredBolusIsFinalizedByTheRecordAfterTheLastKnown() {
        startUnansweredBolus()
        let patchSentAt = pumpManager.state.pumpTime

        advanceClock(by: 173)
        link.deliverFullStatus([
            "2f030301000020ee0d800200800000063703f7ab",
            "2f03030200ca31cc172f20009d092493c917d076",
            "2f030303ab563703f7005ea202009a0827bb"
        ])
        settle()
        XCTAssertNil(pumpManager.state.bolusDose)

        link.notify("20000138" + "03f700")
        settle()
        XCTAssertEqual(pumpManager.state.currentSequenceNumber, 824)

        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 824, patchId: 247, start: patchSentAt.addingTimeInterval(2), amount: 0.3, delivered: 0.3)
        )
        syncRecords()

        let started = delegate.batches.first?.events.first?.dose
        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 0.3, accuracy: 0.001)
        XCTAssertEqual(pumpManager.recordStore.records.first?.outcome?.hasPrefix("finalized bolus"), true)
        XCTAssertEqual(delegate.alerts.count, 0)
        XCTAssertEqual(delegate.errors.count, 1)
        XCTAssertEqual(uncertain.count, 1)
        XCTAssertEqual(uncertain.first?.cause, .unanswered)
        XCTAssertEqual(uncertain.first?.phase, .settled(.byRecord))
        XCTAssertEqual(uncertain.first?.delivered ?? 0, 0.3, accuracy: 0.001)
    }

    func testGarbledBolusAnswerIsAnUnansweredCommand() {
        let state = activePatchState(patchId: 247, scheduledRate: 0.6, sequence: 823, reservoir: 120)
        makeManager(state)

        link.script(CommandType.SET_BOLUS, .garbled(["0f13280000007b00ec009786a8178900"]))

        XCTAssertTrue(isUncertainDelivery(commandBolus(0.3)))
        settle()

        XCTAssertEqual(link.writtenCommands, [CommandType.SET_BOLUS])
        XCTAssertEqual(pumpManager.state.bolusDose?.confirmation, .uncertain)
        XCTAssertNil(pumpManager.state.bolusDose?.recordSequence)
        XCTAssertEqual(delegate.batches.count, 1)
        XCTAssertEqual(delegate.batches.first?.events.first?.dose?.isMutable, true)
        XCTAssertEqual(uncertainDeliveryErrors, 1)
        XCTAssertEqual(delegate.errors.count, 1)
        XCTAssertTrue(pumpManager.status.deliveryIsUncertain)

        XCTAssertNotNil(commandBolus(0.3))

        advanceClock(by: 173)
        link.deliverFullStatus([
            "2f030301000020ee0d800200800000063703f7ab",
            "2f03030200ca31cc172f20009d092493c917d076",
            "2f030303ab563703f7005ea202009a0827bb"
        ])
        advanceClock(by: 15 * Self.minute)
        confirmRecordSequence()
        syncRecords()

        let started = delegate.batches.first?.events.first?.dose
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(delegate.alerts.count, 0)
        XCTAssertFalse(pumpManager.status.deliveryIsUncertain)
    }

    func testRecordWithTheBolusNumberButAnotherStartFinalizesIt() {
        let started = completeAnsweredBolus()
        MedtrumLogger.pumpManager = pumpManager
        defer { MedtrumLogger.pumpManager = nil }

        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(
                sequence: 123,
                patchId: 236,
                start: Date.fromMedtrumSeconds(0x17A8_8697).addingTimeInterval(5 * Self.minute),
                amount: 2.0,
                delivered: 1.0
            )
        )
        syncRecords()

        XCTAssertEqual(pumpManager.recordStore.records.first?.outcome?.hasPrefix("finalized bolus"), true)
        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 1.0, accuracy: 0.001, "what its record said")
        XCTAssertTrue(delegate.logEntries.contains { $0.message.contains("finalizing it with it, by its number") })
    }

    func testRecordWithTheBolusNumberButAnotherAmountFinalizesIt() {
        let started = completeAnsweredBolus()
        MedtrumLogger.pumpManager = pumpManager
        defer { MedtrumLogger.pumpManager = nil }

        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 123, patchId: 236, start: Date.fromMedtrumSeconds(0x17A8_8697), amount: 1.5, delivered: 1.5)
        )
        syncRecords()

        XCTAssertEqual(pumpManager.recordStore.records.first?.outcome?.hasPrefix("finalized bolus"), true)
        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 1.5, accuracy: 0.001, "what its record said")
        XCTAssertTrue(delegate.logEntries.contains { $0.message.contains("finalizing it with it, by its number") })
    }

    func testBolusRecordPastAnAlarmThatTookItsNumberFinalizesIt() {
        let started = completeAnsweredBolus()
        pumpManager.state.currentSequenceNumber = 124

        link.script(CommandType.GET_RECORD, PatchBytes.otherRecord(type: 3, sequence: 123, patchId: 236))
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 124, patchId: 236, start: Date.fromMedtrumSeconds(0x17A8_8697), amount: 2.0, delivered: 1.95)
        )
        syncRecords()

        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 124)
        XCTAssertEqual(pumpManager.recordStore.records.first { $0.id == 124 }?.outcome?.hasPrefix("finalized bolus"), true)
        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 1.95, accuracy: 0.001, "what its record said")
        XCTAssertTrue(pumpManager.state.answeredBolusRecords.contains(124))
        XCTAssertTrue(uncertain.isEmpty)
    }

    func testBolusRecordPastAnAlarmThatTookItsNumberOfAnotherAmountIsNotTaken() {
        assertRecordPastAnAlarmIsNotTaken(start: Date.fromMedtrumSeconds(0x17A8_8697), amount: 1.5)
    }

    func testBolusRecordPastAnAlarmThatTookItsNumberFromAnotherStartIsNotTaken() {
        assertRecordPastAnAlarmIsNotTaken(start: Date.fromMedtrumSeconds(0x17A8_8697 + 5), amount: 2.0)
    }

    func testBolusRecordPastAnAlarmThatTookItsNumberIsTakenAfterARestartBetweenThem() throws {
        let started = completeAnsweredBolus()
        pumpManager.state.currentSequenceNumber = 124

        link.script(CommandType.GET_RECORD, PatchBytes.otherRecord(type: 3, sequence: 123, patchId: 236))
        link.script(CommandType.GET_RECORD, .timeout)
        syncRecords()
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 123)
        XCTAssertTrue(finals(of: started).isEmpty)

        try restart(from: delegate.savedState)
        XCTAssertEqual(pumpManager.state.awaitingRecord.first?.snapshot.answeredRecordTaken, true, "saved with it")
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 124, patchId: 236, start: Date.fromMedtrumSeconds(0x17A8_8697), amount: 2.0, delivered: 1.95)
        )
        syncRecords()

        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 124)
        let final = try XCTUnwrap(finals(of: started).last)
        XCTAssertEqual(final.deliveredUnits ?? 0, 1.95, accuracy: 0.001, "what its record said")
    }

    private func assertRecordPastAnAlarmIsNotTaken(start: Date, amount: Double, line: UInt = #line) {
        let started = completeAnsweredBolus()
        pumpManager.state.currentSequenceNumber = 124

        link.script(CommandType.GET_RECORD, PatchBytes.otherRecord(type: 3, sequence: 123, patchId: 236))
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 124, patchId: 236, start: start, amount: amount, delivered: amount)
        )
        syncRecords()

        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 124, line: line)
        XCTAssertEqual(pumpManager.recordStore.records.first { $0.id == 124 }?.outcome, "unmatched", line: line)
        XCTAssertTrue(finals(of: started).isEmpty, line: line)
        XCTAssertEqual(pumpManager.state.awaitingRecord.first?.snapshot.answeredRecordTaken, true, line: line)
    }

    func testRecordOfAnAnsweredBolusReadAgainAfterARestartIsNotTakenForAnUnansweredOne() throws {
        let patchSentAt = Date.fromMedtrumSeconds(0x17A8_8697)
        let (cancelled, unanswered) = try cancelledThenUnansweredBolus(patchSentAt: patchSentAt)

        delegate.batchReply = .hold
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 123, patchId: 236, start: patchSentAt, amount: 2.0, delivered: 0.4)
        )
        link.script(CommandType.GET_RECORD, .timeout)
        syncRecords()

        assertOneFinal(of: cancelled)
        XCTAssertEqual(finals(of: cancelled).last?.deliveredUnits ?? 0, 0.4, accuracy: 0.001)

        var raw = pumpManager.state.rawValue
        raw["syncedSequenceNumber"] = 122
        let data = try PropertyListSerialization.data(fromPropertyList: raw, format: .binary, options: 0)
        let saved = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        delegate.batchReply = .acknowledge
        delegate.releaseHeldBatches()
        settle()
        makeManager(MedtrumPumpState(rawValue: saved))

        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 123, patchId: 236, start: patchSentAt, amount: 2.0, delivered: 0.4)
        )
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 124, patchId: 236, start: patchSentAt.addingTimeInterval(1), amount: 2.0, delivered: 2.0)
        )
        syncRecords()

        XCTAssertEqual(pumpManager.recordStore.records.first { $0.id == 123 }?.outcome, "answered bolus finalized already")
        assertOneFinal(of: unanswered)
        XCTAssertEqual(finals(of: unanswered).last?.deliveredUnits ?? 0, 2.0, accuracy: 0.001)
        XCTAssertEqual(Set(finals(of: cancelled).map(\.deliveredUnits)), [0.4])
    }

    func testRecordOfAnAnsweredBolusFinalizedWithoutItIsNotTakenForAnUnansweredOne() throws {
        let patchSentAt = Date.fromMedtrumSeconds(0x17A8_8697)
        let (cancelled, unanswered) = try cancelledThenUnansweredBolus(patchSentAt: patchSentAt)

        advanceClock(by: 57 * Self.minute)
        link.onQueue {
            RecordSyncer.finalizeOverdueDosesUnread(pumpManager: self.pumpManager)
        }
        settle()
        assertOneFinal(of: cancelled)
        XCTAssertEqual(finals(of: unanswered).count, 0)
        XCTAssertEqual(pumpManager.state.awaitingRecord.filter { !$0.isFinalized }.count, 1)

        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 123, patchId: 236, start: patchSentAt, amount: 2.0, delivered: 0.4)
        )
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 124, patchId: 236, start: patchSentAt.addingTimeInterval(1), amount: 2.0, delivered: 2.0)
        )
        syncRecords()

        XCTAssertEqual(pumpManager.recordStore.records.first { $0.id == 123 }?.outcome, "answered bolus finalized already")
        assertOneFinal(of: unanswered)
        XCTAssertEqual(finals(of: unanswered).last?.deliveredUnits ?? 0, 2.0, accuracy: 0.001)
    }

    func testDoseEndedWithTheLinkLostWaitsTheMaximumForItsRecord() throws {
        makeManager(activePatchState(patchId: 236, scheduledRate: 0.6, sequence: 122, reservoir: 168.6))
        confirmRecordSequence()

        link.script(CommandType.SET_BOLUS, fragments: "0f13280000007b00ec009786a8178900")
        XCTAssertNil(commandBolus(2.0))
        link.notify("202210000800280d0000000000")
        link.script(CommandType.CANCEL_BOLUS, fragments: "0714040000004800")
        guard case .success? = commandCancelBolus() else {
            XCTFail("Cancel failed")
            return
        }
        settle()
        let cancelled = try XCTUnwrap(delegate.batches.first?.events.first?.dose)
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, pumpManager.state.currentSequenceNumber)

        let settleUnread = {
            self.link.onQueue {
                RecordSyncer.finalizeOverdueDosesUnread(pumpManager: self.pumpManager)
            }
            self.settle()
        }

        advanceClock(by: 16 * Self.minute)
        settleUnread()
        XCTAssertEqual(finals(of: cancelled).count, 0)

        advanceClock(by: 44 * Self.minute)
        settleUnread()
        assertOneFinal(of: cancelled)
        XCTAssertEqual(finals(of: cancelled).last?.deliveredUnits ?? 0, 0.4, accuracy: 0.001)
    }

    func testFullStatusThatFailsValidationDoesNotEndAnOverdueBolus() {
        startUnansweredBolus()
        advanceClock(by: 173)
        let lastSync = pumpManager.state.lastSync

        var garbled = SynchronizePacketResponse(
            state: .active,
            bolus: BolusData(type: 0, completed: true, delivered: 0.1),
            reservoir: 6553.5,
            storage: StorageData(sequence: 823, patchId: 247),
            activeAlarms: []
        )
        garbled.receivedUptime += uptimeOffset.value
        link.onQueue {
            self.pumpManager.handleStatus(garbled, duringReconnect: false, fullSync: true)
        }
        settle()

        XCTAssertNotNil(pumpManager.state.bolusDose, "still running")
        XCTAssertTrue(pumpManager.status.deliveryIsUncertain)
        XCTAssertEqual(pumpManager.state.lastSync, lastSync)
        XCTAssertTrue(pumpManager.isRunningBolusOverdue)

        link.deliverFullStatus([
            "2f030301000020ee0d800200800000063703f7ab",
            "2f03030200ca31cc172f20009d092493c917d076",
            "2f030303ab563703f7005ea202009a0827bb"
        ])
        settle()

        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertGreaterThan(pumpManager.state.lastSync, lastSync)
    }

    func testHeartbeatAsksForAFullStatusOnceTheRunningBolusIsOverdue() {
        makeManager(activePatchState(patchId: 236, scheduledRate: 0.6, sequence: 122, reservoir: 168.6))
        link.script(CommandType.SET_BOLUS, fragments: "0f13280000007b00ec009786a8178900")
        XCTAssertNil(commandBolus(2.0))
        settle()
        XCTAssertEqual(pumpManager.state.bolusState, .inProgress)

        pumpManager.state.lastSync = Date.now.addingTimeInterval(-3 * Self.minute)
        XCTAssertNil(pumpManager.heartbeatSync(), "not while it may still be delivering")

        advanceClock(by: 6 * Self.minute + 1)
        XCTAssertTrue(pumpManager.isRunningBolusOverdue)
        XCTAssertEqual(pumpManager.heartbeatSync(), .full)

        pumpManager.state.lastSync = Date.now.addingTimeInterval(-90)
        XCTAssertEqual(pumpManager.heartbeatSync(), .full, "sooner than the freshness interval")

        pumpManager.state.lastSync = Date.now.addingTimeInterval(-30)
        XCTAssertNil(pumpManager.heartbeatSync(), "not on every heartbeat")
    }

    func testRunningBolusEndIsEstimatedAtTheObservedRate() {
        let state = activePatchState(patchId: 236, scheduledRate: 0.7, sequence: 936, reservoir: 75.35)
        alignPatchClock(state, patchTime: Self.patchTime(397_084_665))
        makeManager(state)
        XCTAssertEqual(pumpManager.estimatedDuration(toBolus: 2), 120, accuracy: 0.001)

        link.script(CommandType.SET_BOLUS, fragments: "0f1343000000a903ec00f907ab17b300")
        XCTAssertNil(commandBolus(2))
        settle()

        let started = delegate.batches.first?.events.first?.dose
        XCTAssertEqual(started?.isMutable, true)
        XCTAssertEqual(started.map { $0.endDate.timeIntervalSince($0.startDate) } ?? 0, 120, accuracy: 0.001)
    }
}
