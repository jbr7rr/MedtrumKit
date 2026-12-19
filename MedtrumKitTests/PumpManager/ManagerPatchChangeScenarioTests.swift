import LoopKit
@testable import MedtrumKit
import XCTest

final class ManagerPatchChangeScenarioTests: MedtrumManagerTestCase {
    static let oldPatchId: UInt64 = 270
    static let newPatchId: UInt64 = 271
    static let scheduledRate = 0.8

    // MARK: The new patch takes commands

    func testTempBasalAndBolusRightAfterActivationFollowingAHaltedPatchAreSent() {
        makeManager(activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 0.5))
        link.notify(Self.notification(state: .reservoirEmpty, suspendedAt: Date.now.addingTimeInterval(-2 * Self.minute)))
        settle()
        XCTAssertEqual(pumpManager.state.basalState, .suspended)

        XCTAssertEqual(deactivate(), true)
        XCTAssertEqual(activate(), true)
        link.notify(Self.notification(state: .active, reservoir: 199))
        settle()
        XCTAssertEqual(pumpManager.state.basalState, .active)

        link.script(CommandType.SET_TEMP_BASAL, PatchBytes.segmentAnswer(
            command: CommandType.SET_TEMP_BASAL,
            type: .ABSOLUTE_TEMP,
            rate: 1.2,
            sequence: 0,
            patchId: Self.newPatchId,
            start: Self.patchSecond(Date.now)
        ))
        XCTAssertNil(commandTempBasal(1.2, duration: 30 * Self.minute))

        link.script(CommandType.SET_BOLUS, Self.bolusAnswer(record: 1, start: Date.now))
        XCTAssertNil(commandBolus(0.5))
        settle()

        XCTAssertEqual(
            Array(link.writtenCommands.suffix(2)),
            [CommandType.SET_TEMP_BASAL, CommandType.SET_BOLUS],
            "no cancel first: the old patch's basal state is not the new one's"
        )
        XCTAssertNotNil(pumpManager.state.bolusDose)
        XCTAssertEqual(pumpManager.state.basalState, .tempBasal)
    }

    // MARK: One suspend per patch change

    func testDeactivatingAHaltedPatchReportsNoSecondSuspend() {
        makeManager(activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 0.5))
        let haltedAt = Self.patchSecond(Date.now.addingTimeInterval(-2 * Self.minute))
        link.notify(Self.notification(state: .reservoirEmpty, suspendedAt: haltedAt))
        settle()
        XCTAssertEqual(reports(of: .suspend).map(\.startDate), [haltedAt])

        XCTAssertEqual(deactivate(), true)

        XCTAssertEqual(reports(of: .suspend).map(\.startDate), [haltedAt])
        XCTAssertEqual(reports(of: .resume).count, 0)
        XCTAssertEqual(pumpManager.state.basalDose.type, .suspend)
        XCTAssertEqual(pumpManager.state.basalDose.startDate, haltedAt)
        XCTAssertEqual(pumpManager.state.previousPatch?.patchId, Self.oldPatchId.toData(length: 4))
    }

    func testDeactivatingARunningPatchReportsItsSuspend() {
        makeManager(activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50))

        let before = Date.now
        XCTAssertEqual(deactivate(), true)

        let suspends = reports(of: .suspend)
        XCTAssertEqual(suspends.count, 1)
        XCTAssertGreaterThanOrEqual(suspends.first?.startDate ?? .distantPast, before)
        XCTAssertEqual(pumpManager.state.basalState, .suspended, "no patch delivers until the next one's session starts")
        XCTAssertTrue(pumpManager.state.patchSessionEnded)
    }

    func testDeactivatingASuspendedPatchReportsASuspendOnlyWhenForced() throws {
        makeManager(activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50))
        link.notify(PatchBytes.suspendNotification(suspendedAt: Self.patchSecond(Date.now.addingTimeInterval(-10 * Self.minute))))
        settle()
        XCTAssertEqual(reports(of: .suspend).count, 1)
        let suspended = pumpManager.state.rawValue

        XCTAssertEqual(deactivate(), true)
        XCTAssertEqual(reports(of: .suspend).count, 1)
        XCTAssertEqual(reports(of: .resume).count, 0)

        hostSuspendedSince = try XCTUnwrap(reports(of: .suspend).first?.startDate)
        try restart(from: suspended)
        pumpManager.forceDeactivatePatch()
        settle()
        XCTAssertEqual(reports(of: .suspend).count, 1, "the forced one's own")
        XCTAssertEqual(delegate.batches.flatMap(\.events).compactMap(\.dose).map(\.type), [.resume, .suspend])
        XCTAssertGreaterThan(pumpManager.state.basalDose.startDate, Date.now.addingTimeInterval(-Self.minute))
    }

    func testForcingASuspendedPatchResumesItsSuspendBeforeReportingAnother() throws {
        let suspendedAt = Self.patchSecond(Date.now.addingTimeInterval(-10 * Self.minute))
        let lastHeardAt = Date.now.addingTimeInterval(-4 * Self.minute)
        makeManager(suspendedPatchState(since: suspendedAt, lastHeardAt: lastHeardAt, showing: .suspended))

        let forcedAt = Date.now
        pumpManager.forceDeactivatePatch()
        settle()

        let doses = delegate.batches.flatMap(\.events).compactMap(\.dose)
        XCTAssertEqual(doses.map(\.type), [.resume, .suspend])
        let resumedAt = try XCTUnwrap(doses.first?.startDate)
        let suspendedAgainAt = try XCTUnwrap(doses.last?.startDate)
        XCTAssertEqual(resumedAt, lastHeardAt, "where it was last known suspended")
        XCTAssertGreaterThan(LoopOrderingChecker.stored(suspendedAgainAt), LoopOrderingChecker.stored(resumedAt), "in a later second")
        XCTAssertGreaterThanOrEqual(suspendedAgainAt, forcedAt, "when forced")

        XCTAssertEqual(activate(), true)
        assertEachSuspendResumedOnItsOwn(storedBefore: suspendedAt)
    }

    func testForcingASuspendedPatchResumesItsSuspendAtItsLastSuspendedStatusNotACommandsAnswer() throws {
        let suspendedAt = Self.patchSecond(Date.now.addingTimeInterval(-10 * Self.minute))
        makeManager(suspendedPatchState(since: suspendedAt, lastHeardAt: suspendedAt, showing: .suspended))
        link.notify(Self.notification(state: .suspended))
        settle()
        let shownSuspendedAt = try XCTUnwrap(pumpManager.state.lastShownNotDeliveringAt)
        XCTAssertGreaterThan(shownSuspendedAt, suspendedAt.addingTimeInterval(9 * Self.minute), "the status's")

        link.script(CommandType.SET_BASAL_PROFILE, PatchBytes.segmentAnswer(
            command: CommandType.SET_BASAL_PROFILE,
            type: .SUSPEND_MANUAL,
            rate: 0,
            sequence: 10,
            patchId: Self.oldPatchId,
            start: suspendedAt
        ))
        let result: Result<BasalRateSchedule, Error>? = completion(of: "syncBasalRateSchedule") { done in
            self.pumpManager.syncBasalRateSchedule(items: [RepeatingScheduleValue(startTime: 0, value: 0.7)], completion: done)
        }
        settle()
        XCTAssertNotNil(try result?.get())
        XCTAssertGreaterThan(pumpManager.state.lastSync, shownSuspendedAt, "the answer's")
        XCTAssertEqual(pumpManager.state.lastShownNotDeliveringAt, shownSuspendedAt)

        pumpManager.forceDeactivatePatch()
        settle()

        let doses = delegate.batches.flatMap(\.events).compactMap(\.dose)
        XCTAssertEqual(doses.map(\.type), [.resume, .suspend])
        XCTAssertEqual(doses.first?.startDate, shownSuspendedAt, "where its last status showed it suspended")

        XCTAssertEqual(activate(), true)
        assertEachSuspendResumedOnItsOwn(storedBefore: suspendedAt)
    }

    func testBaseResetUnderASuspendedPatchResumesItsSuspendBeforeReportingAnother() throws {
        let suspendedAt = Self.patchSecond(Date.now.addingTimeInterval(-10 * Self.minute)).addingTimeInterval(0.4)
        makeManager(suspendedPatchState(since: suspendedAt, lastHeardAt: suspendedAt, showing: .active))
        let stoppedAt = Date.now.addingTimeInterval(-Self.minute)

        pumpManager.handleBaseReset(deliveryStoppedAt: stoppedAt)
        settle()

        let doses = delegate.batches.flatMap(\.events).compactMap(\.dose)
        XCTAssertEqual(doses.map(\.type), [.resume, .suspend])
        XCTAssertEqual(doses.first?.startDate, MedtrumPumpManager.earliestResume(after: suspendedAt))
        XCTAssertEqual(doses.last?.startDate, stoppedAt)

        XCTAssertEqual(activate(), true)
        assertEachSuspendResumedOnItsOwn(storedBefore: suspendedAt)
    }

    func testForcingADeactivatedPatchKeepsThePreviousPatch() {
        makeManager(activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50))
        XCTAssertEqual(deactivate(), true)
        let deactivatedAt = pumpManager.state.previousPatch?.deactivatedAt

        pumpManager.forceDeactivatePatch()
        settle()

        XCTAssertEqual(pumpManager.state.previousPatch?.patchId, Self.oldPatchId.toData(length: 4))
        XCTAssertEqual(pumpManager.state.previousPatch?.deactivatedAt, deactivatedAt)
        XCTAssertEqual(reports(of: .suspend).count, 1)
    }

    func testDeactivationRetractsTheExpiryReminderBeforeTheNextPatchIssuesItsOwn() {
        let id = Self.expiryReminderIdentifier
        makeManager(activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50))
        XCTAssertEqual(deactivate(), true)
        XCTAssertEqual(expiryReminderActions, [.retracted(Self.expiryReminderIdentifier)])

        XCTAssertEqual(activate(), true)
        XCTAssertEqual(expiryReminderActions, [.retracted(id), .retracted(id), .issued(id)], "retracted again as it is issued")
    }

    func testForcedDeactivationRetractsTheExpiryReminder() {
        makeManager(activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50))
        pumpManager.forceDeactivatePatch()
        settle()
        XCTAssertEqual(expiryReminderActions, [.retracted(Self.expiryReminderIdentifier)])
    }

    func testBaseResetRetractsTheExpiryReminder() {
        makeManager(activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50))
        pumpManager.handleBaseReset(deliveryStoppedAt: Date.now)
        settle()
        XCTAssertEqual(expiryReminderActions, [.retracted(Self.expiryReminderIdentifier)])
    }

    func testActivationOverASessionThatNeverEndedReplacesTheExpiryReminder() {
        let state = MedtrumPumpState(nil)
        state.isOnboarded = true
        state.pumpState = .primed
        state.basalSchedule = BasalSchedule(entries: [RepeatingScheduleValue(startTime: 0, value: Self.scheduledRate)])
        makeManager(state)
        let id = Self.expiryReminderIdentifier
        XCTAssertEqual(activate(), true)
        XCTAssertEqual(expiryReminderActions, [.retracted(id), .issued(id)])

        pumpManager.state.pumpState = .primed
        XCTAssertEqual(activate(), true)
        XCTAssertEqual(expiryReminderActions, [.retracted(id), .issued(id), .retracted(id), .issued(id)])
    }

    func testActivationAfterASessionEndedWithItsReminderPendingReplacesTheExpiryReminder() {
        makeManager(endedSessionState())
        let id = Self.expiryReminderIdentifier
        XCTAssertEqual(expiryReminderActions, [])

        XCTAssertEqual(activate(), true)
        XCTAssertEqual(expiryReminderActions, [.retracted(id), .issued(id)])
    }

    func testChangedPatchSettingsRescheduleTheExpiryReminderFromTheActivation() throws {
        let state = activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50)
        state.patchActivatedAt = Date.now.addingTimeInterval(-10 * Self.hour)
        state.notificationAfterActivation = 70 * Self.hour
        makeManager(state)
        let id = Self.expiryReminderIdentifier

        pumpManager.rescheduleExpiryReminder()
        settle()

        XCTAssertEqual(expiryReminderActions, [.retracted(id), .issued(id)])
        let delay = try XCTUnwrap(expiryReminderDelays.last)
        XCTAssertEqual(delay, 60 * Self.hour, accuracy: 2, "the set time after the activation, not after the change")
        let body = try XCTUnwrap(delegate.alerts.last?.foregroundContent?.body)
        XCTAssertTrue(body.contains("10"), "the hours left when it is due: \(body)")
    }

    func testChangedPatchSettingsPastTheReminderTimeOnlyRetractTheExpiryReminder() {
        let state = activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50)
        state.patchActivatedAt = Date.now.addingTimeInterval(-71 * Self.hour)
        state.notificationAfterActivation = 70 * Self.hour
        makeManager(state)

        pumpManager.rescheduleExpiryReminder()
        settle()

        XCTAssertEqual(expiryReminderActions, [.retracted(Self.expiryReminderIdentifier)])
    }

    func testChangedPatchSettingsInExtendedModeOnlyRetractTheExpiryReminder() {
        let state = activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50)
        state.expiryMode = .extended
        makeManager(state)

        pumpManager.rescheduleExpiryReminder()
        settle()

        XCTAssertEqual(expiryReminderActions, [.retracted(Self.expiryReminderIdentifier)])
    }

    func testChangedPatchSettingsWithoutAPatchSessionOnlyRetractTheExpiryReminder() {
        makeManager(endedSessionState())

        pumpManager.rescheduleExpiryReminder()
        settle()

        XCTAssertEqual(expiryReminderActions, [.retracted(Self.expiryReminderIdentifier)])
    }

    private static let expiryReminderIdentifier = MedtrumAlert.patchExpiredNotification(after: 0).alert.identifier

    private var expiryReminderActions: [FakePumpManagerDelegate.AlertAction] {
        delegate.alertActions.filter {
            $0 == .issued(Self.expiryReminderIdentifier) || $0 == .retracted(Self.expiryReminderIdentifier)
        }
    }

    // MARK: The new patch's session

    func testActivationResumesAfterTheSuspendTheDeactivationReported() throws {
        makeManager(activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50))
        XCTAssertEqual(deactivate(), true)
        XCTAssertEqual(activate(), true)

        let suspends = reports(of: .suspend)
        let resumes = reports(of: .resume)
        XCTAssertEqual(suspends.count, 1)
        XCTAssertEqual(resumes.count, 1)
        let suspendedAt = try XCTUnwrap(suspends.first?.startDate)
        let resumedAt = try XCTUnwrap(resumes.first?.startDate)
        XCTAssertGreaterThan(LoopOrderingChecker.stored(resumedAt), LoopOrderingChecker.stored(suspendedAt), "in a later second")
        XCTAssertEqual(patchReplacements.count, 1)
        XCTAssertLessThanOrEqual(try XCTUnwrap(patchReplacements.first?.date), resumedAt)
        XCTAssertLessThanOrEqual(resumedAt.timeIntervalSince(try XCTUnwrap(patchReplacements.first?.date)), 1)
        XCTAssertFalse(pumpManager.state.patchSessionEnded)
        XCTAssertEqual(pumpManager.state.patchId, Self.newPatchId.toData(length: 4))
    }

    func testDeactivationSuspendTheHostDidNotStoreGoesOutAgainWithTheActivationsResume() throws {
        makeManager(activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50))
        delegate.batchReply = .fail(NSError(domain: "host", code: 1))
        XCTAssertEqual(deactivate(), true)
        let suspend = try XCTUnwrap(reports(of: .suspend).first)

        try restart(from: delegate.savedState)
        XCTAssertEqual(activate(), true)

        let batch = try XCTUnwrap(delegate.batches.first { $0.events.contains { $0.dose?.type == .resume } })
        let doses = batch.events.compactMap(\.dose)
        XCTAssertEqual(doses.map(\.type), [.suspend, .resume], "again, ahead of the resume")
        XCTAssertEqual(doses.first?.syncIdentifier, suspend.syncIdentifier)
    }

    func testActivationResumeTheHostDidNotStoreGoesOutAgainAfterARestart() throws {
        makeManager(activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50))
        XCTAssertEqual(deactivate(), true)
        hostSuspendedSince = try XCTUnwrap(reports(of: .suspend).first?.startDate)
        delegate.batchReply = .fail(NSError(domain: "host", code: 1))
        XCTAssertEqual(activate(), true)
        let resume = try XCTUnwrap(reports(of: .resume).first)

        try restart(from: delegate.savedState)
        link.deliverFullStatus(
            notification: Self.notification(state: .active, storage: (sequence: 1, patchId: Self.newPatchId)),
            duringReconnect: false
        )
        settle()

        let doses = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
        XCTAssertEqual(doses.filter { $0.type == .resume }.map(\.syncIdentifier), [resume.syncIdentifier], "again")
        XCTAssertTrue(pumpManager.state.heldBasalDoses.isEmpty, "stored")
    }

    func testFirstActivationReportsOnlyThePatchReplacement() {
        let state = MedtrumPumpState(nil)
        state.isOnboarded = true
        state.pumpState = .primed
        state.basalSchedule = BasalSchedule(entries: [RepeatingScheduleValue(startTime: 0, value: Self.scheduledRate)])
        makeManager(state)

        XCTAssertEqual(activate(), true)

        XCTAssertEqual(delegate.batches.flatMap(\.events).compactMap(\.dose).map(\.type), [])
        XCTAssertEqual(patchReplacements.count, 1)
        XCTAssertEqual(pumpManager.state.basalState, .active)
        XCTAssertEqual(pumpManager.state.basalDose.type, .resume)
    }

    func testActivationAfterASessionThatNeverEndedEndsItsTempBasalThere() throws {
        let state = activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50)
        let tempBasal = runningTempBasal(rate: 1.5, startedAgo: 10 * Self.minute, duration: 30 * Self.minute)
        state.basalDose = tempBasal
        state.basalState = .tempBasal
        state.pumpState = .primed
        makeManager(state)

        let before = Date.now
        XCTAssertEqual(activate(), true)

        let start = try XCTUnwrap(patchReplacements.first?.date)
        XCTAssertGreaterThanOrEqual(start, before)
        let finals = reports(of: .tempBasal).filter { !$0.isMutable }
        XCTAssertEqual(finals.count, 1)
        XCTAssertEqual(finals.first?.startDate, tempBasal.startDate)
        XCTAssertEqual(finals.first?.endDate, start)
        XCTAssertEqual(reports(of: .basal).map(\.startDate), [start])
        XCTAssertEqual(reports(of: .suspend).count, 0)
        XCTAssertEqual(reports(of: .resume).count, 0)
        XCTAssertEqual(pumpManager.state.basalState, .active)
    }

    func testActivationAfterASessionThatNeverEndedWarnsOfTheBolusInFlight() {
        let state = activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50)
        let bolus = UnfinalizedDose(
            units: 2,
            duration: 80,
            activationType: .manualNoRecommendation,
            insulinType: nil,
            startDate: Date.now.addingTimeInterval(-30)
        )
        bolus.noteCommand(sentAt: bolus.startDate, uptime: nil, sequence: 10)
        state.bolusDose = bolus
        state.pumpState = .primed
        makeManager(state)

        XCTAssertEqual(activate(), true)

        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertEqual(reports(of: .bolus).filter { !$0.isMutable }.count, 1)
        XCTAssertEqual(uncertainDeliveryErrors, 1)
        XCTAssertEqual(uncertain.map(\.cause), [.patchDeactivated])
        XCTAssertEqual(uncertain.first?.phase, .settled(.byEstimate))
    }

    // MARK: An activation whose answer was lost

    func testRetriedActivationStartsTheSessionOfADeliveringPatch() throws {
        makeManager(endedSessionState())
        XCTAssertEqual(activateWithTheAnswerLostByAnEarlierBuild(), true)

        let activatedAt = Self.patchSecond(Date.now.addingTimeInterval(-Self.minute))
        link.notify(Self.notification(state: .active, activatedAt: activatedAt, storage: (sequence: 1, patchId: Self.newPatchId)))
        settle()
        XCTAssertTrue(pumpManager.state.patchSessionEnded)

        let retriedAt = Date.now
        XCTAssertEqual(activate(), true)

        let resumes = reports(of: .resume)
        XCTAssertEqual(resumes.count, 1)
        XCTAssertEqual(resumes.first?.startDate.timeIntervalSince(activatedAt) ?? -1, 0, accuracy: 1, "the patch's start")
        XCTAssertEqual(patchReplacements.count, 1)
        XCTAssertEqual(patchReplacements.first?.date.timeIntervalSince(activatedAt) ?? -1, 0, accuracy: 1, "not the retry's")
        XCTAssertFalse(pumpManager.state.patchSessionEnded)
        XCTAssertEqual(pumpManager.state.basalState, .active)
        XCTAssertEqual(pumpManager.state.patchActivatedAt, activatedAt, "the patch's own, not the retry's")
        let delay = try XCTUnwrap(expiryReminderDelays.last)
        XCTAssertEqual(delay, pumpManager.state.notificationAfterActivation - retriedAt.timeIntervalSince(activatedAt), accuracy: 2)

        let batches = delegate.batches.count
        let alerts = delegate.alerts.count
        XCTAssertEqual(activate(), true)
        XCTAssertEqual(delegate.batches.count, batches)
        XCTAssertEqual(delegate.alerts.count, alerts)
        XCTAssertEqual(pumpManager.state.patchActivatedAt, activatedAt)

        link.notify(Self.notification(state: .active, storage: (sequence: 1, patchId: Self.newPatchId)))
        settle()
        XCTAssertEqual(pumpManager.state.patchId, Self.newPatchId.toData(length: 4))
    }

    func testRetriedActivationWithThePreviousPatchsStartCountsFromTheRetry() throws {
        let state = endedSessionState()
        state.pumpState = .active
        makeManager(state)

        let retriedAt = Date.now
        XCTAssertEqual(activate(), true)

        XCTAssertGreaterThanOrEqual(pumpManager.state.patchActivatedAt ?? .distantPast, retriedAt)
        let delay = try XCTUnwrap(expiryReminderDelays.last)
        XCTAssertEqual(delay, pumpManager.state.notificationAfterActivation, accuracy: 1)
    }

    func testRetriedActivationOfASuspendedPatchResumesOnItsFirstDeliveringStatus() throws {
        makeManager(endedSessionState())
        XCTAssertEqual(activateWithTheAnswerLostByAnEarlierBuild(), true)

        link.notify(Self.notification(state: .hourlyMaxSuspended, storage: (sequence: 1, patchId: Self.newPatchId)))
        settle()
        XCTAssertEqual(activate(), true)

        XCTAssertEqual(reports(of: .resume).count, 0)
        XCTAssertEqual(patchReplacements.count, 1)
        XCTAssertFalse(pumpManager.state.patchSessionEnded)
        XCTAssertEqual(pumpManager.state.basalState, .suspended)
        XCTAssertEqual(pumpManager.state.basalDose.type, .suspend)
        guard case .deviceState? = commandBolus(0.5) else {
            XCTFail("a suspended patch is sent no bolus")
            return
        }

        let resumedAt = Self.patchSecond(Date.now)
        link.notify(PatchBytes.basalNotification(
            type: .STANDARD,
            sequence: 1,
            patchId: Self.newPatchId,
            start: resumedAt,
            rate: Self.scheduledRate
        ))
        settle()

        let resumes = reports(of: .resume)
        XCTAssertEqual(resumes.count, 1)
        XCTAssertEqual(resumes.first?.startDate.timeIntervalSince(resumedAt) ?? -1, 0, accuracy: 1)
        XCTAssertEqual(pumpManager.state.basalState, .active)
    }

    // MARK: An activation whose answer was lost, its session started on its own

    func testLostActivationAnswerStartsTheSessionOnTheFirstRunningStatus() throws {
        makeManager(endedSessionState())
        link.notify(Self.notification(state: .primed, primeProgress: 240))
        settle()
        XCTAssertEqual(activateWithTheAnswerLost(), true)
        XCTAssertNotNil(pumpManager.state.activationSentAt)
        XCTAssertTrue(pumpManager.state.patchSessionEnded)

        let activatedAt = Self.patchSecond(Date.now.addingTimeInterval(-Self.minute))
        link.notify(Self.notification(state: .active, activatedAt: activatedAt, storage: (sequence: 1, patchId: Self.newPatchId)))
        settle()

        XCTAssertFalse(pumpManager.state.patchSessionEnded)
        XCTAssertNil(pumpManager.state.activationSentAt)
        let resumes = reports(of: .resume)
        XCTAssertEqual(resumes.count, 1)
        XCTAssertEqual(resumes.first?.startDate.timeIntervalSince(activatedAt) ?? -1, 0, accuracy: 1, "the patch's start")
        XCTAssertEqual(patchReplacements.count, 1)
        XCTAssertEqual(pumpManager.state.basalState, .active)
        XCTAssertEqual(pumpManager.state.patchActivatedAt, activatedAt)
        assertEachSuspendResumedOnItsOwn(storedBefore: try XCTUnwrap(hostSuspendedSince))

        link.notify(Self.notification(state: .active, storage: (sequence: 1, patchId: Self.newPatchId)))
        settle()
        XCTAssertEqual(pumpManager.state.patchId, Self.newPatchId.toData(length: 4))
        link.script(CommandType.SET_TEMP_BASAL, PatchBytes.segmentAnswer(
            command: CommandType.SET_TEMP_BASAL,
            type: .ABSOLUTE_TEMP,
            rate: 1.2,
            sequence: 1,
            patchId: Self.newPatchId,
            start: Self.patchSecond(Date.now)
        ))
        XCTAssertNil(commandTempBasal(1.2, duration: 30 * Self.minute))
        XCTAssertEqual(pumpManager.state.basalState, .tempBasal)

        let batches = delegate.batches.count
        XCTAssertEqual(activate(), true)
        XCTAssertEqual(delegate.batches.count, batches)
        XCTAssertEqual(patchReplacements.count, 1)
    }

    func testLostActivationAnswerStartsTheSessionOnTheFirstRunningStatusAfterARestart() throws {
        makeManager(endedSessionState())
        XCTAssertEqual(activateWithTheAnswerLost(), true)
        let sentAt = try XCTUnwrap(pumpManager.state.activationSentAt)

        try restart(from: delegate.savedState)
        XCTAssertEqual(pumpManager.state.activationSentAt, sentAt, "saved")
        XCTAssertTrue(pumpManager.state.patchSessionEnded)

        let activatedAt = Self.patchSecond(Date.now.addingTimeInterval(-2 * Self.minute))
        link.deliverFullStatus(notification: Self.notification(
            state: .active,
            basal: (type: .STANDARD, start: activatedAt, patchId: Self.newPatchId),
            reservoir: 199,
            activatedAt: activatedAt,
            storage: (sequence: 1, patchId: Self.newPatchId)
        ), duringReconnect: true)
        settle()

        XCTAssertFalse(pumpManager.state.patchSessionEnded)
        XCTAssertNil(pumpManager.state.activationSentAt)
        let resumes = reports(of: .resume)
        XCTAssertEqual(resumes.count, 1)
        XCTAssertEqual(resumes.first?.startDate.timeIntervalSince(activatedAt) ?? -1, 0, accuracy: 1, "the patch's start")
        XCTAssertEqual(patchReplacements.count, 1)
        XCTAssertEqual(pumpManager.state.basalState, .active)
        assertEachSuspendResumedOnItsOwn(storedBefore: try XCTUnwrap(hostSuspendedSince))
    }

    func testLostActivationAnswerDatesThePatchReplacementAtTheActivation() throws {
        makeManager(endedSessionState())
        XCTAssertEqual(activateWithTheAnswerLost(), true)

        let activatedAt = Self.patchSecond(Date.now.addingTimeInterval(-2 * Self.minute))
        let startedAt = Date.now
        link.notify(Self.notification(state: .active, activatedAt: activatedAt, storage: (sequence: 1, patchId: Self.newPatchId)))
        settle()

        XCTAssertFalse(pumpManager.state.patchSessionEnded)
        XCTAssertEqual(patchReplacements.count, 1)
        let replacedAt = try XCTUnwrap(patchReplacements.first?.date)
        XCTAssertEqual(replacedAt.timeIntervalSince(activatedAt), 0, accuracy: 1, "the patch's start")
        XCTAssertLessThan(replacedAt, startedAt.addingTimeInterval(-Self.minute), "not the session's")
        XCTAssertLessThanOrEqual(replacedAt, try XCTUnwrap(reports(of: .resume).first?.startDate))
    }

    func testLostActivationAnswerDatesThePatchReplacementNoEarlierThanThePreviousSessionsEnd() throws {
        makeManager(endedSessionState())
        let deactivatedAt = try XCTUnwrap(pumpManager.state.previousPatch?.deactivatedAt)
        XCTAssertEqual(activateWithTheAnswerLost(), true)
        pumpManager.state.pumpTime = pumpManager.state.pumpTimeSyncedAt.addingTimeInterval(2 * Self.minute)

        let activatedAt = Self.patchSecond(Date.now.addingTimeInterval(-2 * Self.minute))
        XCTAssertGreaterThan(activatedAt, deactivatedAt)
        link.notify(Self.notification(state: .active, activatedAt: activatedAt, storage: (sequence: 1, patchId: Self.newPatchId)))
        settle()

        XCTAssertFalse(pumpManager.state.patchSessionEnded)
        XCTAssertEqual(patchReplacements.count, 1)
        let replacedAt = try XCTUnwrap(patchReplacements.first?.date)
        XCTAssertEqual(replacedAt, deactivatedAt)
        XCTAssertLessThanOrEqual(replacedAt, try XCTUnwrap(reports(of: .resume).first?.startDate))
    }

    func testLostActivationAnswerDatesThePatchReplacementNoLaterThanTheResume() throws {
        let state = endedSessionState()
        let suspendedAt = Date.now.addingTimeInterval(-10 * Self.minute)
        state.basalDose = UnfinalizedDose(suspendStartTime: suspendedAt)
        hostSuspendedSince = suspendedAt
        makeManager(state)
        let deactivatedAt = try XCTUnwrap(pumpManager.state.previousPatch?.deactivatedAt)
        XCTAssertEqual(activateWithTheAnswerLost(), true)
        pumpManager.state.pumpTime = pumpManager.state.pumpTimeSyncedAt.addingTimeInterval(2 * Self.minute)

        let activatedAt = Self.patchSecond(Date.now.addingTimeInterval(-2 * Self.minute))
        XCTAssertGreaterThan(activatedAt, deactivatedAt)
        link.notify(Self.notification(state: .active, activatedAt: activatedAt, storage: (sequence: 1, patchId: Self.newPatchId)))
        settle()

        XCTAssertFalse(pumpManager.state.patchSessionEnded)
        XCTAssertEqual(patchReplacements.count, 1)
        let replacedAt = try XCTUnwrap(patchReplacements.first?.date)
        let resumeAt = try XCTUnwrap(reports(of: .resume).first?.startDate)
        XCTAssertLessThan(resumeAt, deactivatedAt, "the suspend began earlier, the resume lands before the deactivation")
        XCTAssertLessThanOrEqual(replacedAt, resumeAt)
    }

    func testAnsweredActivationDatesThePatchReplacementAtTheSessionStart() throws {
        makeManager(activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50))
        XCTAssertEqual(deactivate(), true)

        let before = Date.now
        XCTAssertEqual(activate(), true)
        let after = Date.now

        XCTAssertEqual(patchReplacements.count, 1)
        let replacedAt = try XCTUnwrap(patchReplacements.first?.date)
        XCTAssertGreaterThanOrEqual(replacedAt, before)
        XCTAssertLessThanOrEqual(replacedAt, after)
        XCTAssertGreaterThanOrEqual(replacedAt, try XCTUnwrap(pumpManager.state.previousPatch?.deactivatedAt))
    }

    func testRunningStatusWithNoActivationSentStartsNoSession() {
        makeManager(endedSessionState())
        link.notify(Self.notification(state: .primed, primeProgress: 240))
        settle()
        XCTAssertNil(pumpManager.state.activationSentAt)

        link.notify(Self.notification(
            state: .active,
            basal: (type: .STANDARD, start: Self.patchSecond(Date.now), patchId: Self.newPatchId),
            activatedAt: Self.patchSecond(Date.now.addingTimeInterval(-Self.minute)),
            storage: (sequence: 1, patchId: Self.newPatchId)
        ))
        settle()

        XCTAssertEqual(pumpManager.state.pumpState, .active)
        XCTAssertTrue(pumpManager.state.patchSessionEnded)
        XCTAssertEqual(reports(of: .resume).count, 0)
        XCTAssertEqual(patchReplacements.count, 0)
        XCTAssertEqual(pumpManager.state.basalState, .suspended)
    }

    func testOldPatchRunningAfterALostActivationAnswerStartsNoSession() {
        makeManager(endedSessionState())
        link.notify(Self.notification(state: .primed, primeProgress: 240))
        settle()
        XCTAssertEqual(activateWithTheAnswerLost(), true)

        link.notify(Self.notification(
            state: .active,
            basal: (type: .STANDARD, start: Self.patchSecond(Date.now), patchId: Self.oldPatchId),
            storage: (sequence: 12, patchId: Self.oldPatchId)
        ))
        link.notify(Data([PatchState.active.rawValue]).hexEncodedString())
        settle()

        XCTAssertTrue(pumpManager.state.patchSessionEnded)
        XCTAssertNotNil(pumpManager.state.activationSentAt)
        XCTAssertEqual(reports(of: .resume).count, 0)
        XCTAssertEqual(patchReplacements.count, 0)
    }

    func testSessionStartedOnItsOwnKeepsThePatchIdForTheDosesBeforeTheNextStatus() throws {
        makeManager(endedSessionState())
        link.notify(Self.notification(state: .primed, primeProgress: 240))
        settle()
        XCTAssertEqual(activateWithTheAnswerLost(), true)

        let activatedAt = Self.patchSecond(Date.now.addingTimeInterval(-Self.minute))
        link.notify(Self.notification(state: .active, activatedAt: activatedAt, storage: (sequence: 2, patchId: Self.newPatchId)))
        settle()
        XCTAssertFalse(pumpManager.state.patchSessionEnded)
        XCTAssertEqual(pumpManager.state.patchId, Self.newPatchId.toData(length: 4))
        XCTAssertEqual(pumpManager.state.sessionStartSequence, 2)
        XCTAssertEqual(pumpManager.state.currentSequenceNumber, 2)

        link.script(CommandType.SET_TEMP_BASAL, PatchBytes.segmentAnswer(
            command: CommandType.SET_TEMP_BASAL,
            type: .ABSOLUTE_TEMP,
            rate: 1.2,
            sequence: 3,
            patchId: Self.newPatchId,
            start: Self.patchSecond(Date.now)
        ))
        XCTAssertNil(commandTempBasal(1.2, duration: 30 * Self.minute))
        let bolusStart = Self.patchSecond(Date.now)
        link.script(CommandType.SET_BOLUS, Self.bolusAnswer(record: 4, start: bolusStart))
        XCTAssertNil(commandBolus(1))
        settle()
        XCTAssertEqual(pumpManager.state.bolusDose?.recordSequence, 4, "its answer is this patch's")
        let started = try XCTUnwrap(reports(of: .bolus).first)

        link.notify(Self.notification(
            state: .active,
            bolus: (completed: true, delivered: 1),
            storage: (sequence: 4, patchId: Self.newPatchId)
        ))
        settle()
        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertEqual(pumpManager.state.sessionStartSequence, 2, "not taken up again")
        XCTAssertEqual(pumpManager.state.answeredBolusRecords, [4])

        link.script(CommandType.GET_RECORD, PatchBytes.otherRecord(type: 3, sequence: 1, patchId: Self.newPatchId))
        link.script(CommandType.GET_RECORD, PatchBytes.otherRecord(type: 3, sequence: 2, patchId: Self.newPatchId))
        link.script(CommandType.GET_RECORD, PatchBytes.basalRecord(
            sequence: 3,
            patchId: Self.newPatchId,
            type: .STANDARD,
            start: activatedAt,
            end: Self.patchSecond(Date.now),
            rate: Self.scheduledRate,
            delivered: 0
        ))
        link.script(CommandType.GET_RECORD, PatchBytes.bolusRecord(
            sequence: 4,
            patchId: Self.newPatchId,
            start: bolusStart,
            amount: 1,
            delivered: 1
        ))
        syncRecords()

        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 1, accuracy: 0.001)
        XCTAssertTrue(uncertain.isEmpty)
        XCTAssertEqual(delegate.errors.count, 0)
        XCTAssertFalse(delegate.alerts.contains { $0.identifier.alertIdentifier.hasPrefix("com.nightscout.medtrumkit.bolus-not-counted") })
        XCTAssertNil(pumpManager.state.unconfirmedTempBasal)
        XCTAssertEqual(pumpManager.state.basalState, .tempBasal)
    }

    func testRunningStatusDuringTheActivationWriteStartsOneSession() {
        makeManager(endedSessionState())
        link.notify(Self.notification(state: .primed, primeProgress: 240))
        settle()

        scriptTimeSync()
        link.script(CommandType.ACTIVATE, .fragments(Self.activateAnswer(start: Date.now))) {
            self.link.notify(Self.notification(
                state: .active,
                activatedAt: Self.patchSecond(Date.now),
                storage: (sequence: 0, patchId: Self.newPatchId)
            ))
        }
        XCTAssertEqual(runActivation(), true)
        settle()

        XCTAssertFalse(pumpManager.state.patchSessionEnded)
        XCTAssertNil(pumpManager.state.activationSentAt)
        XCTAssertEqual(reports(of: .resume).count, 1)
        XCTAssertEqual(patchReplacements.count, 1)
        XCTAssertEqual(expiryReminderDelays.count, 1, "one session started")
        XCTAssertEqual(pumpManager.state.patchId, Self.newPatchId.toData(length: 4))
    }

    func testSuspendedRunningStatusStartsTheSessionItsSuspendStandingUntilItDelivers() {
        makeManager(endedSessionState())
        link.notify(Self.notification(state: .primed, primeProgress: 240))
        settle()
        XCTAssertEqual(activateWithTheAnswerLost(), true)

        link.notify(Self.notification(state: .hourlyMaxSuspended, storage: (sequence: 1, patchId: Self.newPatchId)))
        settle()

        XCTAssertFalse(pumpManager.state.patchSessionEnded)
        XCTAssertEqual(patchReplacements.count, 1)
        XCTAssertEqual(reports(of: .resume).count, 0)
        XCTAssertEqual(pumpManager.state.basalState, .suspended)
        XCTAssertEqual(pumpManager.state.basalDose.type, .suspend)
        guard case .deviceState? = commandBolus(0.5) else {
            XCTFail("a suspended patch is sent no bolus")
            return
        }

        let resumedAt = Self.patchSecond(Date.now)
        link.notify(PatchBytes.basalNotification(
            type: .STANDARD,
            sequence: 1,
            patchId: Self.newPatchId,
            start: resumedAt,
            rate: Self.scheduledRate
        ))
        settle()

        let resumes = reports(of: .resume)
        XCTAssertEqual(resumes.count, 1)
        XCTAssertEqual(resumes.first?.startDate.timeIntervalSince(resumedAt) ?? -1, 0, accuracy: 1)
        XCTAssertEqual(pumpManager.state.basalState, .active)
    }

    func testRunningStatusNamingNoIdStartsNoSessionTheNextNamingOneDoes() {
        makeManager(endedSessionState())
        link.notify(Self.notification(state: .primed, primeProgress: 240))
        settle()
        XCTAssertEqual(activateWithTheAnswerLost(), true)

        link.notify(Data([PatchState.active.rawValue]).hexEncodedString())
        settle()
        XCTAssertEqual(pumpManager.state.pumpState, .active)
        XCTAssertTrue(pumpManager.state.patchSessionEnded)
        XCTAssertNotNil(pumpManager.state.activationSentAt)
        XCTAssertEqual(patchReplacements.count, 0)

        link.notify(Self.notification(state: .active, storage: (sequence: 1, patchId: Self.newPatchId)))
        settle()
        XCTAssertFalse(pumpManager.state.patchSessionEnded)
        XCTAssertNil(pumpManager.state.activationSentAt)
        XCTAssertEqual(patchReplacements.count, 1)
        XCTAssertEqual(reports(of: .resume).count, 1)
    }

    func testSessionStartQueuedBehindAnOperationHoldingThePatchRunsOnceItIsOver() {
        makeManager(endedSessionState())
        link.notify(Self.notification(state: .primed, primeProgress: 240))
        settle()
        XCTAssertEqual(activateWithTheAnswerLost(), true)

        let held = pumpManager.betweenCommands { () -> Bool in
            link.notify(Self.notification(state: .active, storage: (sequence: 1, patchId: Self.newPatchId)))
            return pumpManager.state.patchSessionEnded
        }
        XCTAssertEqual(held, true, "not started while the patch is held")

        settle()
        XCTAssertFalse(pumpManager.state.patchSessionEnded)
        XCTAssertEqual(patchReplacements.count, 1)
        XCTAssertEqual(reports(of: .resume).count, 1)
    }

    func testOldPatchOfAnUnknownIdRunningWithTheMarkerSetStartsNoSession() throws {
        makeManager(endedSessionState())
        link.notify(Self.notification(state: .primed, primeProgress: 240))
        settle()
        XCTAssertEqual(activateWithTheAnswerLost(), true)
        link.notify(Data([PatchState.active.rawValue]).hexEncodedString())
        settle()
        XCTAssertEqual(activate(), true)
        pumpManager.forceDeactivatePatch()
        settle()
        XCTAssertEqual(pumpManager.state.previousPatch?.patchId, Data())
        let replacements = patchReplacements.count
        let resumes = reports(of: .resume).count

        XCTAssertEqual(activateWithTheAnswerLost(), true)
        XCTAssertNotNil(pumpManager.state.activationSentAt)
        link.notify(Self.notification(
            state: .active,
            basal: (type: .STANDARD, start: Self.patchSecond(Date.now), patchId: Self.newPatchId),
            storage: (sequence: 2, patchId: Self.newPatchId)
        ))
        settle()

        XCTAssertTrue(pumpManager.state.patchSessionEnded)
        XCTAssertEqual(pumpManager.state.pumpState, .none, "not taken")
        XCTAssertEqual(patchReplacements.count, replacements)
        XCTAssertEqual(reports(of: .resume).count, resumes)
        XCTAssertEqual(pumpManager.state.basalDose.type, .suspend)
    }

    func testActivationMarkerGoesWithARefusedActivationOrANextPatchsSetup() {
        makeManager(endedSessionState())
        link.notify(Self.notification(state: .primed, primeProgress: 240))
        settle()

        for refusal in [MedtrumWriteError.invalidResponse(code: 8), .notConnected] {
            scriptTimeSync()
            link.script(CommandType.ACTIVATE, .failure(refusal))
            XCTAssertEqual(runActivation(), false)
            XCTAssertNil(pumpManager.state.activationSentAt, "\(refusal)")
        }

        XCTAssertEqual(activateWithTheAnswerLost(), true)
        link.notify(Self.notification(state: .primed, primeProgress: 240))
        settle()
        XCTAssertNotNil(pumpManager.state.activationSentAt, "primed: kept")

        link.notify(Self.notification(state: .filled))
        settle()
        XCTAssertNil(pumpManager.state.activationSentAt)
    }

    func testNoneStatusWithTheMarkerSetKeepsItAndTheSessionStillStartsOnItsOwn() {
        makeManager(endedSessionState())
        link.notify(Self.notification(state: .primed, primeProgress: 240))
        settle()
        XCTAssertEqual(activateWithTheAnswerLost(), true)

        link.notify(Self.notification(state: .none))
        link.notify(Data([0x55]).hexEncodedString())
        settle()
        XCTAssertEqual(pumpManager.state.pumpState, .none)
        XCTAssertNotNil(pumpManager.state.activationSentAt, "kept")

        link.notify(Self.notification(state: .active, storage: (sequence: 1, patchId: Self.newPatchId)))
        settle()
        XCTAssertFalse(pumpManager.state.patchSessionEnded)
        XCTAssertNil(pumpManager.state.activationSentAt)
        XCTAssertEqual(patchReplacements.count, 1)
        XCTAssertEqual(reports(of: .resume).count, 1)
    }

    func testPrimingANextPatchClearsAStaleMarker() throws {
        let state = endedSessionState()
        state.pumpSN = Data([0x01, 0x02, 0x03, 0x04])
        state.pumpState = .filled
        state.activationSentAt = Date.now.addingTimeInterval(-Self.hour)
        makeManager(state)

        link.script(CommandType.PRIME, PatchBytes.answer(command: CommandType.PRIME, body: Data()))
        let result: MedtrumPrimePatchResult? = completion(of: "primePatch") { done in
            self.pumpManager.primePatch(done)
        }
        settle()
        guard case .success? = result else {
            XCTFail("primed: \(String(describing: result))")
            return
        }

        XCTAssertNil(pumpManager.state.activationSentAt)
        XCTAssertNil(MedtrumPumpState(rawValue: try XCTUnwrap(delegate.savedState)).activationSentAt, "saved")

        link.notify(Self.notification(state: .active, storage: (sequence: 1, patchId: Self.newPatchId)))
        settle()
        XCTAssertTrue(pumpManager.state.patchSessionEnded)
        XCTAssertEqual(patchReplacements.count, 0)
    }

    func testSettingsOfferTheActivationOfARunningPatchWithNoSession() {
        let state = endedSessionState()
        state.pumpState = .active
        makeManager(state)

        var activations: [Bool] = []
        var baseSetups = 0
        let viewModel = MedtrumKitSettingsViewModel(
            pumpManager, {}, { activations.append($0) }, {}, {}, {}, {}, {}, {}, {}, { baseSetups += 1 }
        )
        XCTAssertTrue(viewModel.showsActivatePatch)
        viewModel.toPumpActivation()
        viewModel.activatePatchPressed()
        XCTAssertEqual(activations, [true, true], "to the activation, not to priming")
        XCTAssertEqual(baseSetups, 0)
        XCTAssertEqual(MedtrumKitUICoordinator.initialScreens(for: pumpManager), [.patchActivationScreen])

        makeManager(activePatchState(patchId: Self.newPatchId, scheduledRate: Self.scheduledRate, sequence: 1, reservoir: 199))
        let running = MedtrumKitSettingsViewModel(pumpManager, {}, { activations.append($0) }, {}, {}, {}, {}, {}, {}, {}, { baseSetups += 1 })
        XCTAssertFalse(running.showsActivatePatch)
        XCTAssertEqual(MedtrumKitUICoordinator.initialScreens(for: pumpManager), [.settingsScreen])

        makeManager(endedSessionState())
        let none = MedtrumKitSettingsViewModel(pumpManager, {}, { activations.append($0) }, {}, {}, {}, {}, {}, {}, {}, { baseSetups += 1 })
        none.activatePatchPressed()
        XCTAssertEqual(baseSetups, 1)
        XCTAssertEqual(activations, [true, true])
    }

    // MARK: Commands with no session

    func testEveryCommandIsRefusedForARunningPatchWithNoSession() {
        let state = endedSessionState()
        state.pumpState = .active
        state.basalState = .active
        makeManager(state)

        for error in [commandBolus(0.5), commandTempBasal(1.2, duration: 30 * Self.minute), commandTempBasal(0, duration: 0)] {
            guard case let .deviceState(refusal)? = error, case .noActivePatch? = refusal as? MedtrumConnectError else {
                XCTFail("refused for no session: \(String(describing: error))")
                continue
            }
        }
        for error in [commandResume(), commandSuspend()] {
            guard case .noActivePatch? = error as? MedtrumConnectError else {
                XCTFail("refused for no session: \(String(describing: error))")
                continue
            }
        }
        guard case let .failure(.deviceState(refusal))? = commandCancelBolus(), case .noActivePatch? = refusal as? MedtrumConnectError else {
            XCTFail("the cancel refused for no session")
            return
        }
        let cleared: Bool? = completion(of: "clearAlert") { done in
            self.pumpManager.clearAlert(alertType: .hourly, completion: done)
        }
        XCTAssertEqual(cleared, false)
        settle()

        XCTAssertEqual(link.writtenCommands, [], "nothing written")
        XCTAssertEqual(MedtrumConnectError.noActivePatch.errorDescription, "No patch is active. Activate a patch first.")
    }

    func testACommandQueuedBehindADeactivationIsRefused() {
        makeManager(activePatchState(patchId: Self.oldPatchId, scheduledRate: Self.scheduledRate, sequence: 10, reservoir: 50))
        let refused = expectation(description: "resumeDelivery")
        let outcome = Locked<Error?>(nil)
        link.script(
            CommandType.STOP_PATCH,
            .fragments(PatchBytes.answer(command: CommandType.STOP_PATCH, body: UInt64(10).toData(length: 2) + Self.oldPatchId.toData(length: 2)))
        ) {
            XCTAssertFalse(self.pumpManager.state.patchSessionEnded)
            self.pumpManager.resumeDelivery { error in
                outcome.value = error
                refused.fulfill()
            }
        }
        let result: MedtrumDeactivatePatchResult? = completion(of: "deactivatePatch") { done in
            self.pumpManager.deactivatePatch(done)
        }
        wait(for: [refused], timeout: 5)
        settle()

        guard case .success? = result else {
            XCTFail("Not deactivated: \(String(describing: result))")
            return
        }
        guard case .noActivePatch? = outcome.value as? MedtrumConnectError else {
            XCTFail("refused once the session ended: \(String(describing: outcome.value))")
            return
        }
        XCTAssertEqual(link.writtenCommands.filter { $0 != CommandType.STOP_PATCH }, [], "nothing but the stop")
        XCTAssertEqual(reports(of: .resume).count, 0)
    }
}
