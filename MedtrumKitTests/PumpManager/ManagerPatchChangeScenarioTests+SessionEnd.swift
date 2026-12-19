import LoopKit
@testable import MedtrumKit
import XCTest

extension ManagerPatchChangeScenarioTests {
    // MARK: A session forced to end while a command is out

    func testSessionForcedToEndDuringASetTempBasalLeavesNothingOfItAfterARestart() throws {
        makeManager(activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50))
        let atForce = Locked<PumpManager.RawStateValue?>(nil)
        link.script(CommandType.SET_TEMP_BASAL, .fragments(PatchBytes.segmentAnswer(
            command: CommandType.SET_TEMP_BASAL,
            type: .ABSOLUTE_TEMP,
            rate: 1.2,
            sequence: 10,
            patchId: Self.oldPatchId,
            start: Self.patchSecond(Date.now)
        ))) {
            self.pumpManager.forceDeactivatePatch()
            atForce.value = self.pumpManager.state.rawValue
        }
        let error = commandTempBasal(1.2, duration: 30 * Self.minute)
        settle()

        guard case let .deviceState(refusal)? = error, case .noActivePatch? = refusal as? MedtrumConnectError else {
            XCTFail("the set fails, the session ended: \(String(describing: error))")
            return
        }
        XCTAssertNil(pumpManager.state.pendingTempBasal)
        XCTAssertNil(pumpManager.state.unconfirmedTempBasal)
        XCTAssertEqual(pumpManager.state.basalState, .suspended)
        XCTAssertEqual(reports(of: .tempBasal).count, 0)
        XCTAssertNotNil(atForce.value?["pendingTempBasal"], "pending as it was forced")

        try restart(from: atForce.value)
        XCTAssertNil(pumpManager.state.pendingTempBasal)
        XCTAssertNil(pumpManager.state.unconfirmedTempBasal)
        XCTAssertEqual(pumpManager.state.basalState, .suspended)
        XCTAssertFalse(pumpManager.status.deliveryIsUncertain)
        XCTAssertTrue(uncertain.isEmpty)

        XCTAssertEqual(activate(), true)
        XCTAssertEqual(pumpManager.state.basalState, .active)
        XCTAssertNil(pumpManager.state.unconfirmedTempBasal)
        XCTAssertFalse(pumpManager.status.deliveryIsUncertain)
        XCTAssertEqual(reports(of: .tempBasal).count, 0)
        XCTAssertEqual(uncertainDeliveryErrors, 0)
    }

    func testSessionForcedToEndDuringAnUnansweredSetTempBasalKeepsNothing() throws {
        makeManager(activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50))
        link.script(CommandType.SET_TEMP_BASAL, .timeout) {
            self.pumpManager.forceDeactivatePatch()
        }
        let error = commandTempBasal(1.2, duration: 30 * Self.minute)
        settle()

        guard case let .deviceState(refusal)? = error, case .noActivePatch? = refusal as? MedtrumConnectError else {
            XCTFail("the set fails, the session ended: \(String(describing: error))")
            return
        }
        XCTAssertNil(pumpManager.state.pendingTempBasal)
        XCTAssertNil(pumpManager.state.unconfirmedTempBasal)
        XCTAssertEqual(pumpManager.state.basalState, .suspended)
        XCTAssertTrue(uncertain.isEmpty)

        XCTAssertEqual(activate(), true)
        XCTAssertEqual(pumpManager.state.basalState, .active)
        XCTAssertNil(pumpManager.state.unconfirmedTempBasal)
        XCTAssertEqual(reports(of: .tempBasal).count, 0)
    }

    func testSessionForcedToEndDuringASuspendFailsIt() {
        makeManager(activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50))
        link.script(CommandType.SUSPEND_PUMP, .fragments(["071c050000001800"])) {
            self.pumpManager.forceDeactivatePatch()
        }
        let error = commandSuspend()
        settle()

        guard case .noActivePatch? = error as? MedtrumConnectError else {
            XCTFail("the suspend fails, the session ended: \(String(describing: error))")
            return
        }
        XCTAssertEqual(reports(of: .suspend).count, 1, "the session's")
        XCTAssertEqual(pumpManager.state.basalState, .suspended)
    }

    func testSessionForcedToEndDuringASetBolusFinalizesItAtItsFullAmount() throws {
        makeManager(activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50))
        let answer = UInt64(11).toData(length: 2) + Self.oldPatchId.toData(length: 2) + Date.now.toMedtrumSeconds()
        link.script(CommandType.SET_BOLUS, .fragments(PatchBytes.answer(command: CommandType.SET_BOLUS, body: answer))) {
            self.pumpManager.forceDeactivatePatch()
        }
        XCTAssertNil(commandBolus(1.5), "delivered")
        settle()

        let boluses = reports(of: .bolus)
        XCTAssertEqual(Set(boluses.map(\.syncIdentifier)).count, 1, "one bolus")
        XCTAssertTrue(boluses.allSatisfy { !$0.isMutable }, "final at once")
        XCTAssertEqual(boluses.first?.deliveredUnits ?? 0, 1.5, accuracy: 0.001, "the full amount")
        XCTAssertEqual(boluses.first?.programmedUnits ?? 0, 1.5, accuracy: 0.001)
        XCTAssertEqual(uncertainDeliveryErrors, 1)
        XCTAssertEqual(countedAtSessionEndAlerts, 1)
        XCTAssertEqual(uncertain.map(\.cause), [.patchDeactivated])
        XCTAssertEqual(uncertain.first?.phase, .settled(.byEstimate))
        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertNil(pumpManager.state.pendingBolus)
        XCTAssertEqual(pumpManager.state.bolusState, .noBolus)
        XCTAssertFalse(pumpManager.state.awaitingRecord.contains { $0.type == .bolus && !$0.isFinalized }, "waiting on no record")

        XCTAssertEqual(activate(), true)
        link.notify(Self.notification(state: .active, storage: (sequence: 1, patchId: Self.newPatchId)))
        settle()
        link.script(CommandType.SET_BOLUS, Self.bolusAnswer(record: 2, start: Date.now))
        XCTAssertNil(commandBolus(0.5), "the next patch's first bolus")
        settle()
        XCTAssertNotNil(pumpManager.state.bolusDose)
        XCTAssertEqual(uncertainDeliveryErrors, 1, "no more")
    }

    func testSessionForcedToEndDuringAnUnansweredSetBolusCountsItInFullAndWarns() throws {
        makeManager(activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50))
        link.script(CommandType.SET_BOLUS, .timeout) {
            self.pumpManager.forceDeactivatePatch()
        }
        XCTAssertTrue(isUncertainDelivery(commandBolus(1.5)))
        settle()

        let boluses = reports(of: .bolus)
        XCTAssertEqual(Set(boluses.map(\.syncIdentifier)).count, 1)
        XCTAssertTrue(boluses.allSatisfy { !$0.isMutable })
        XCTAssertEqual(boluses.first?.deliveredUnits ?? 0, 1.5, accuracy: 0.001, "in full")
        XCTAssertEqual(uncertainDeliveryErrors, 1)
        XCTAssertEqual(countedAtSessionEndAlerts, 1)
        XCTAssertEqual(uncertain.map(\.phase), [.settled(.byEstimate)])
        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertEqual(pumpManager.state.bolusState, .noBolus)
    }

    func testSessionForcedToEndDuringAnUnansweredSetBolusThenAKillCountsItInFullAfterTheRestart() throws {
        makeManager(activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50))
        let atForce = Locked<PumpManager.RawStateValue?>(nil)
        link.script(CommandType.SET_BOLUS, .timeout) {
            self.pumpManager.forceDeactivatePatch()
            atForce.value = self.pumpManager.state.rawValue
        }
        XCTAssertTrue(isUncertainDelivery(commandBolus(1.5)))
        settle()
        XCTAssertNotNil(atForce.value?["pendingBolus"], "pending as it was forced")

        try restart(from: atForce.value)
        XCTAssertNil(pumpManager.state.pendingBolus)
        XCTAssertNil(pumpManager.state.bolusDose, "not running")
        XCTAssertEqual(pumpManager.state.bolusState, .noBolus)

        link.notify(Self.notification(state: .primed, primeProgress: 240))
        settle()
        XCTAssertEqual(uncertainDeliveryErrors, 1)
        XCTAssertEqual(countedAtSessionEndAlerts, 1)
        XCTAssertEqual(reports(of: .bolus).first?.deliveredUnits ?? 0, 1.5, accuracy: 0.001)

        XCTAssertEqual(activate(), true)
        link.notify(Self.notification(state: .active, storage: (sequence: 1, patchId: Self.newPatchId)))
        settle()

        advanceClock(by: 10 * Self.minute)
        link.deliverFullStatus(
            notification: Self.notification(state: .active, reservoir: 199, storage: (sequence: 1, patchId: Self.newPatchId)),
            duringReconnect: false
        )
        settle()
        link.script(CommandType.GET_RECORD, PatchBytes.otherRecord(type: 3, sequence: 1, patchId: Self.newPatchId))
        syncRecords()
        advanceClock(by: 16 * Self.minute)
        syncRecords()

        let boluses = reports(of: .bolus)
        XCTAssertEqual(Set(boluses.map(\.syncIdentifier)).count, 1)
        XCTAssertFalse(boluses.isEmpty)
        XCTAssertTrue(boluses.allSatisfy { !$0.isMutable }, "final")
        XCTAssertTrue(boluses.allSatisfy { abs(($0.deliveredUnits ?? 0) - 1.5) < 0.001 }, "in full: \(boluses.map(\.deliveredUnits))")
        XCTAssertEqual(uncertainDeliveryErrors, 1, "warned")
        XCTAssertEqual(countedAtSessionEndAlerts, 1, "told")
        XCTAssertEqual(uncertain.map(\.cause), [.patchDeactivated])
        XCTAssertEqual(uncertain.first?.phase, .settled(.byEstimate))

        link.script(CommandType.SET_BOLUS, Self.bolusAnswer(record: 2, start: Date.now))
        XCTAssertNil(commandBolus(0.5), "the next patch's first bolus")
        settle()
        XCTAssertEqual(pumpManager.state.bolusDose?.recordSequence, 2)
    }

    func testBolusLeftRunningByAnEndedSessionIsFinalInFullAsTheNextSessionStarts() throws {
        let state = endedSessionState()
        state.pumpState = .primed
        let bolus = UnfinalizedDose(
            units: 2,
            duration: 120,
            activationType: .manualNoRecommendation,
            insulinType: nil,
            confirmation: .uncertain,
            startDate: Date.now.addingTimeInterval(-2 * Self.minute)
        )
        bolus.noteCommand(sentAt: bolus.startDate, uptime: nil, sequence: 1200)
        state.bolusDose = bolus
        makeManager(state)

        XCTAssertEqual(activate(), true)

        XCTAssertNil(pumpManager.state.bolusDose)
        let finals = reports(of: .bolus).filter { !$0.isMutable }
        XCTAssertEqual(finals.count, 1)
        XCTAssertEqual(finals.first?.deliveredUnits ?? 0, 2, accuracy: 0.001, "in full")
        XCTAssertEqual(countedAtSessionEndAlerts, 1)
        XCTAssertEqual(uncertainDeliveryErrors, 1)
        XCTAssertFalse(pumpManager.state.awaitingRecord.contains { $0.type == .bolus && !$0.isFinalized })
    }

    func testSessionForcedToEndDuringARunningBolusCountsItInFull() throws {
        makeManager(activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50))
        let answer = UInt64(11).toData(length: 2) + Self.oldPatchId.toData(length: 2) + Date.now.toMedtrumSeconds()
        link.script(CommandType.SET_BOLUS, .fragments(PatchBytes.answer(command: CommandType.SET_BOLUS, body: answer)))
        XCTAssertNil(commandBolus(5))
        link.notify(Self.notification(state: .active, bolus: (completed: false, delivered: 0.1)))
        settle()
        XCTAssertEqual(pumpManager.state.bolusDose?.deliveredUnits ?? 0, 0.1, accuracy: 0.001)
        let started = try XCTUnwrap(reports(of: .bolus).first)

        pumpManager.forceDeactivatePatch()
        settle()

        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 5, accuracy: 0.001, "in full")
        XCTAssertEqual(uncertain.map(\.cause), [.patchDeactivated])
        XCTAssertEqual(uncertain.first?.phase, .settled(.byEstimate))
        XCTAssertEqual(uncertainDeliveryErrors, 1)
        XCTAssertEqual(countedAtSessionEndAlerts, 1)
        XCTAssertNil(pumpManager.state.bolusDose)
    }

    func testBolusLeftRunningWithNoSessionByAnEarlierBuildIsFinalInFullAsTheStateIsTakenUp() throws {
        let state = lostActivationAnswerState()
        state.bolusDose = bolusOfTheEndedSession(units: 2, sentAgo: 2 * Self.minute)
        try restart(from: state.rawValue)

        try assertBolusLeftByTheEndedSessionFinalInFullAsTakenUp(units: 2)
    }

    func testBolusLeftWaitingOnItsRecordWithNoSessionByAnEarlierBuildIsFinalInFullAsTheStateIsTakenUp() throws {
        let state = lostActivationAnswerState()
        let bolus = bolusOfTheEndedSession(units: 2, sentAgo: 4 * Self.minute)
        bolus.finish(.completionNotSeen, endedAt: nil)
        state.mutateAwaitingRecord { $0.append(bolus) }
        try restart(from: state.rawValue)

        try assertBolusLeftByTheEndedSessionFinalInFullAsTakenUp(units: 2)
    }

    func testBolusesCountedInFullAtTheSessionEndAreToldOfEachOnItsOwn() throws {
        let state = lostActivationAnswerState()
        let waiting = bolusOfTheEndedSession(units: 1, sentAgo: 10 * Self.minute)
        waiting.finish(.completionNotSeen, endedAt: nil)
        state.mutateAwaitingRecord { $0.append(waiting) }
        state.bolusDose = bolusOfTheEndedSession(units: 2, sentAgo: 2 * Self.minute)
        try restart(from: state.rawValue)

        link.notify(Self.notification(state: .primed, primeProgress: 240))
        settle()

        XCTAssertEqual(countedAtSessionEndAlerts, 2)
        let identifiers = delegate.alerts.map(\.identifier.alertIdentifier).filter {
            $0.hasPrefix("com.nightscout.medtrumkit.bolus-counted-at-session-end")
        }
        XCTAssertEqual(Set(identifiers).count, 2, "one each: \(identifiers)")
        XCTAssertEqual(Set(reports(of: .bolus).filter { !$0.isMutable }.map(\.syncIdentifier)).count, 2)
    }

    func testBolusFinalInFullAsTakenUpIsToldOfWhenAForcedDeactivationCarriesItsFinalBeforeAnyStatus() throws {
        let state = lostActivationAnswerState()
        state.bolusDose = bolusOfTheEndedSession(units: 2, sentAgo: 2 * Self.minute)
        try restart(from: state.rawValue)
        XCTAssertEqual(countedAtSessionEndAlerts, 0, "no host yet")

        pumpManager.forceDeactivatePatch()
        settle()

        XCTAssertTrue(pumpManager.state.awaitingRecord.filter { $0.type == .bolus }.isEmpty, "the host stored its final")
        let finals = reports(of: .bolus).filter { !$0.isMutable }
        XCTAssertFalse(finals.isEmpty)
        XCTAssertTrue(finals.allSatisfy { abs(($0.deliveredUnits ?? 0) - 2) < 0.001 }, "in full")
        XCTAssertEqual(countedAtSessionEndAlerts, 1, "told")
        XCTAssertEqual(uncertainDeliveryErrors, 1, "warned")

        link.notify(Self.notification(state: .primed, primeProgress: 240))
        settle()
        XCTAssertEqual(countedAtSessionEndAlerts, 1)
        XCTAssertEqual(uncertainDeliveryErrors, 1)
    }

    func testBolusTakenOverInFullThenAKillBeforeItIsToldOfIsToldOfAfterTheNextRestart() throws {
        makeManager(activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50))
        let atForce = Locked<PumpManager.RawStateValue?>(nil)
        link.script(CommandType.SET_BOLUS, .timeout) {
            self.pumpManager.forceDeactivatePatch()
            atForce.value = self.pumpManager.state.rawValue
        }
        XCTAssertTrue(isUncertainDelivery(commandBolus(1.5)))
        settle()

        try restart(from: atForce.value)
        XCTAssertEqual(pumpManager.state.awaitingRecord.first?.snapshot.finalDeliveredUnits ?? 0, 1.5, accuracy: 0.001)
        let takenOver = pumpManager.state.rawValue
        XCTAssertNil(takenOver["pendingBolus"])

        try restart(from: takenOver)
        XCTAssertEqual(countedAtSessionEndAlerts, 0)
        link.notify(Self.notification(state: .primed, primeProgress: 240))
        settle()

        XCTAssertEqual(countedAtSessionEndAlerts, 1, "told")
        XCTAssertEqual(uncertainDeliveryErrors, 1, "warned")
        let finals = reports(of: .bolus)
        XCTAssertFalse(finals.isEmpty)
        XCTAssertTrue(finals.allSatisfy { !$0.isMutable && abs(($0.deliveredUnits ?? 0) - 1.5) < 0.001 }, "in full")

        link.notify(Self.notification(state: .primed, primeProgress: 240))
        settle()
        XCTAssertEqual(countedAtSessionEndAlerts, 1)
        XCTAssertEqual(uncertainDeliveryErrors, 1)
    }

    func testBolusFinalInFullAtTheSessionEndTakesNoRecordOfTheNextPatchAtItsOldNumber() throws {
        let state = lostActivationAnswerState()
        state.pumpState = .active
        state.patchId = Self.newPatchId.toData(length: 4)
        state.sessionStartSequence = 1
        state.currentSequenceNumber = 1
        state.syncedSequenceNumber = 1
        let bolus = bolusOfTheEndedSession(units: 2, sentAgo: 4 * Self.minute, confirmation: .confirmed)
        bolus.noteAnswer(recordSequence: 3)
        bolus.finish(.completionNotSeen, endedAt: nil)
        state.mutateAwaitingRecord { $0.append(bolus) }
        try restart(from: state.rawValue)

        link.notify(Self.notification(state: .active, storage: (sequence: 3, patchId: Self.newPatchId)))
        settle()
        XCTAssertFalse(pumpManager.state.patchSessionEnded)
        XCTAssertEqual(pumpManager.state.sessionStartSequence, 1, "taken up there")
        XCTAssertTrue(pumpManager.state.bolusesFinalWithoutRecord.isEmpty)

        link.script(CommandType.GET_RECORD, PatchBytes.otherRecord(type: 3, sequence: 2, patchId: Self.newPatchId))
        link.script(CommandType.GET_RECORD, PatchBytes.bolusRecord(
            sequence: 3,
            patchId: Self.newPatchId,
            start: Self.patchSecond(Date.now.addingTimeInterval(-Self.minute)),
            amount: 0.5,
            delivered: 0.5
        ))
        syncRecords()

        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 3)
        XCTAssertEqual(miscountedAlerts, 0)
        XCTAssertEqual(
            delegate.alerts.filter { $0.identifier.alertIdentifier.hasPrefix("com.nightscout.medtrumkit.bolus-not-counted") }.count,
            1
        )
        XCTAssertEqual(countedAtSessionEndAlerts, 1)
    }

    func testBolusRunningAsThePatchIsDeactivatedKeepsItsLastReportedAmount() throws {
        let started = try runBolusOfOldPatch(units: 5, reported: 0.1)

        XCTAssertEqual(deactivate(), true)

        let final = assertOneFinal(of: started)
        XCTAssertEqual(final?.deliveredUnits ?? 0, 0.1, accuracy: 0.001, "the last amount reported")
        XCTAssertEqual(uncertain.map(\.cause), [.patchDeactivated])
        XCTAssertEqual(countedAtSessionEndAlerts, 0)
        XCTAssertNil(pumpManager.state.bolusDose)
    }

    func testBolusRunningAsTheBaseResetsKeepsItsLastReportedAmount() throws {
        let started = try runBolusOfOldPatch(units: 5, reported: 0.1)

        pumpManager.handleBaseReset(deliveryStoppedAt: Date.now)
        settle()

        let final = assertOneFinal(of: started)
        XCTAssertEqual(final?.deliveredUnits ?? 0, 0.1, accuracy: 0.001, "the last amount reported")
        XCTAssertEqual(uncertain.map(\.cause), [.patchDeactivated])
        XCTAssertEqual(countedAtSessionEndAlerts, 0)
        XCTAssertEqual(baseResetAlerts, 1)
        XCTAssertNil(pumpManager.state.bolusDose)
    }

    // MARK: The basal schedule with no session

    func testBasalScheduleSetWithNoSessionIsKeptForTheNextActivation() throws {
        makeManager(endedSessionState())
        let items = [RepeatingScheduleValue(startTime: 0, value: 1.1), RepeatingScheduleValue(startTime: 12 * Self.hour, value: 0.6)]

        let result: Result<BasalRateSchedule, Error>? = completion(of: "syncBasalRateSchedule") { done in
            self.pumpManager.syncBasalRateSchedule(items: items, completion: done)
        }
        settle()

        XCTAssertNotNil(try result?.get())
        XCTAssertEqual(link.writtenCommands, [])
        XCTAssertEqual(pumpManager.state.basalSchedule.toData(), BasalSchedule(entries: items).toData())
        XCTAssertEqual(
            MedtrumPumpState(rawValue: try XCTUnwrap(delegate.savedState)).basalSchedule.toData(),
            BasalSchedule(entries: items).toData(),
            "saved"
        )

        XCTAssertEqual(activate(), true)
        let activation = try XCTUnwrap(link.writes.first { $0.commandType == CommandType.ACTIVATE }?.packet as? ActivatePacket)
        XCTAssertEqual(activation.basalProfile, BasalSchedule(entries: items).toData())
    }

    func testBasalScheduleSetWhileAPatchRunsWithNoSessionIsRefused() throws {
        let state = endedSessionState()
        state.pumpState = .active
        makeManager(state)
        let before = pumpManager.state.basalSchedule.toData()
        let items = [RepeatingScheduleValue(startTime: 0, value: 1.1)]

        let refused: Result<BasalRateSchedule, Error>? = completion(of: "syncBasalRateSchedule") { done in
            self.pumpManager.syncBasalRateSchedule(items: items, completion: done)
        }
        settle()
        guard case let .failure(error)? = refused, case .noActivePatch? = error as? MedtrumConnectError else {
            XCTFail("refused: \(String(describing: refused))")
            return
        }
        XCTAssertEqual(link.writtenCommands, [])
        XCTAssertEqual(pumpManager.state.basalSchedule.toData(), before)

        makeManager(endedSessionState())
        let kept: Result<BasalRateSchedule, Error>? = completion(of: "syncBasalRateSchedule") { done in
            self.pumpManager.syncBasalRateSchedule(items: items, completion: done)
        }
        settle()
        XCTAssertNotNil(try kept?.get())
        XCTAssertEqual(pumpManager.state.basalSchedule.toData(), BasalSchedule(entries: items).toData())
    }

    // MARK: The session marker

    func testBasalScheduleSetWithTheActivationAnswerLostBeforeAnyStatusIsRefused() throws {
        makeManager(endedSessionState())
        link.notify(Self.notification(state: .primed, primeProgress: 240))
        settle()
        XCTAssertEqual(activateWithTheAnswerLost(), true)
        XCTAssertEqual(pumpManager.state.pumpState, .primed)
        XCTAssertNotNil(pumpManager.state.activationSentAt)
        let before = pumpManager.state.basalSchedule.toData()
        let written = link.writtenCommands

        let refused: Result<BasalRateSchedule, Error>? = completion(of: "syncBasalRateSchedule") { done in
            self.pumpManager.syncBasalRateSchedule(items: [RepeatingScheduleValue(startTime: 0, value: 1.1)], completion: done)
        }
        settle()

        guard case let .failure(error)? = refused, case .noActivePatch? = error as? MedtrumConnectError else {
            XCTFail("refused: \(String(describing: refused))")
            return
        }
        XCTAssertEqual(link.writtenCommands, written)
        XCTAssertEqual(pumpManager.state.basalSchedule.toData(), before)
        XCTAssertEqual(MedtrumPumpState(rawValue: try XCTUnwrap(delegate.savedState)).basalSchedule.toData(), before)
    }

    func testSessionMarkerOfAStateFromBeforeIsTakenFromThePatchState() {
        let cases: [(PatchState, Bool)] = [(.none, true), (.primed, true), (.active, false), (.suspended, false), (.expired, false)]
        for (pumpState, ended) in cases {
            var raw = MedtrumPumpState(nil).rawValue
            raw["pumpState"] = pumpState.rawValue
            raw["patchSessionEnded"] = nil
            XCTAssertEqual(MedtrumPumpState(rawValue: raw).patchSessionEnded, ended, "\(pumpState)")
        }

        XCTAssertTrue(MedtrumPumpState(nil).patchSessionEnded)

        let state = MedtrumPumpState(nil)
        state.patchSessionEnded = false
        XCTAssertFalse(MedtrumPumpState(rawValue: state.rawValue).patchSessionEnded)
    }

    // MARK: Statuses while no session runs

    func testNewPatchsPayloadsAreTakenWithAStaleIdWhileNoSessionRuns() {
        let state = endedSessionState()
        state.patchId = Self.oldPatchId.toData(length: 4)
        makeManager(state)

        link.notify(Self.notification(
            state: .active,
            basal: (type: .STANDARD, start: Self.patchSecond(Date.now), patchId: Self.newPatchId),
            reservoir: 199,
            storage: (sequence: 1, patchId: Self.newPatchId)
        ))
        settle()

        XCTAssertEqual(pumpManager.state.reservoir, 199, accuracy: 0.001)
        XCTAssertEqual(pumpManager.state.patchId, Self.newPatchId.toData(length: 4))
        XCTAssertEqual(pumpManager.state.currentSequenceNumber, 1)
    }

    func testOldPatchsStatusesAfterTheDeactivationAreNotTaken() {
        makeManager(activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50))
        XCTAssertEqual(deactivate(), true)
        let previousPatch = pumpManager.state.previousPatch?.patchId
        let batches = delegate.batches.count

        link.notify(Self.notification(state: .stopped, storage: (sequence: 12, patchId: Self.oldPatchId)))
        settle()

        XCTAssertEqual(pumpManager.state.patchId, Data())
        XCTAssertEqual(pumpManager.state.currentSequenceNumber, 0)

        link.notify(Self.notification(state: .priming, primeProgress: 5))
        settle()

        XCTAssertEqual(pumpManager.state.pumpState, .priming)
        XCTAssertEqual(pumpManager.state.primeProgress, 5)
        XCTAssertEqual(link.disconnects, [true], "the deactivation's only")
        XCTAssertEqual(delegate.batches.count, batches)
        XCTAssertEqual(pumpManager.state.previousPatch?.patchId, previousPatch)
    }

    // MARK: The loop while no session runs

    func testLoopSyncsNothingWithTheOldPatchStoppedAfterItsSessionEnded() {
        makeManager(activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50))
        XCTAssertEqual(deactivate(), true)
        link.notify(Self.notification(state: .stopped, storage: (sequence: 12, patchId: Self.oldPatchId)))
        settle()
        XCTAssertEqual(pumpManager.state.pumpState, .stopped)

        let lastSync = Date.now.addingTimeInterval(-10 * Self.minute)
        pumpManager.state.lastSync = lastSync
        let connects = link.connects
        let writes = link.writtenCommands

        XCTAssertEqual(loopSync(), .some(nil))
        settle()

        XCTAssertEqual(link.connects, connects)
        XCTAssertEqual(link.writtenCommands, writes)
        XCTAssertEqual(pumpManager.state.lastSync, lastSync, "not synced")
    }

    func testLoopSyncsNothingWithAnyTerminatedPatchAfterItsSessionEnded() {
        for pumpState in [PatchState.expired, .patchFault] {
            let state = endedSessionState()
            state.pumpState = pumpState
            let lastSync = Date.now.addingTimeInterval(-10 * Self.minute)
            state.lastSync = lastSync
            makeManager(state)

            XCTAssertEqual(loopSync(), .some(nil), "\(pumpState)")
            settle()

            XCTAssertEqual(link.connects, 0, "\(pumpState)")
            XCTAssertEqual(pumpManager.state.lastSync, lastSync, "not synced: \(pumpState)")
        }
    }

    func testLoopSyncsAPatchInItsSession() {
        let state = activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50)
        let lastSync = Date.now.addingTimeInterval(-10 * Self.minute)
        state.lastSync = lastSync
        makeManager(state)

        XCTAssertNotNil(loopSync())
        settle()

        XCTAssertGreaterThan(pumpManager.state.lastSync, lastSync)
    }

    func testLoopSyncsARunningPatchWithNoSession() {
        let state = endedSessionState()
        state.pumpState = .active
        let lastSync = Date.now.addingTimeInterval(-10 * Self.minute)
        state.lastSync = lastSync
        makeManager(state)

        XCTAssertNotNil(loopSync())
        settle()

        XCTAssertGreaterThan(pumpManager.state.lastSync, lastSync)
    }
}
