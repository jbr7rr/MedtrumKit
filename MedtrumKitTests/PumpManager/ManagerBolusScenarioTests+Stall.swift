import LoopKit
@testable import MedtrumKit
import XCTest

extension ManagerBolusScenarioTests {
    static let stalledBolus: [(TimeInterval, Double?)] = [
        (2, 0.1), (6, 0.2), (10, 0.3), (14, 0.4), (18, 0.5), (22, 0.6), (26, 0.7), (30, 0.8), (34, 0.9),
        (38, 1), (42, 1.1), (46, 1.2), (50, 1.3), (51, nil), (54, 1.4), (58, 1.5), (62, 1.6), (66, 1.7),
        (70, 1.8), (74, 1.9), (78, 2), (82, 2.1), (86, 2.2), (90, 2.3), (94, 2.4), (98, 2.5), (102, 2.6),
        (106, 2.7), (110, nil), (111, 2.8), (115, 2.9), (119, 3), (123, 3.1), (127, 3.2), (131, 3.3),
        (135, 3.4), (139, 3.5), (147, nil), (155, nil), (163, nil), (171, nil), (179, 3.6), (187, nil),
        (195, nil), (203, nil), (211, nil), (217, 3.7), (225, nil), (231, nil), (239, nil), (247, nil),
        (253, 3.8), (261, nil), (269, nil), (277, nil), (285, nil), (287, 3.9), (291, nil), (299, nil),
        (307, nil), (315, nil), (319, 4), (327, nil), (335, nil), (343, nil), (349, 4.1), (351, nil),
        (359, nil), (367, nil), (375, nil), (377, 4.2), (385, nil), (393, nil), (401, nil), (403, 4.3),
        (411, nil), (419, nil), (427, 4.4), (435, nil), (443, nil), (449, 4.5), (457, nil), (465, nil),
        (469, 4.6), (471, nil), (479, nil), (487, 4.7), (495, nil), (503, 4.8), (512, nil), (517, 4.9),
        (525, nil), (529, 5)
    ]

    static let normalBolus: [(TimeInterval, Double?)] = [
        (0, nil), (2, 0.1), (6, 0.2), (10, 0.3), (14, 0.4), (18, 0.5), (22, 0.6), (26, 0.7), (30, 0.8),
        (36, 0.9), (36, nil), (38, 1), (42, 1.1), (46, 1.2), (50, 1.3), (54, 1.4), (58, 1.5), (62, 1.6),
        (66, 1.7), (70, 1.8), (74, 1.9), (78, 2), (82, 2.1), (86, 2.2), (90, 2.3), (94, 2.4), (96, nil),
        (98, 2.5), (102, 2.6), (106, 2.7), (110, 2.8), (114, 2.9), (118, 3), (122, 3.1), (126, 3.2),
        (130, 3.3), (134, 3.4), (138, 3.5), (142, 3.6), (146, 3.7), (150, 3.8), (154, 3.9), (156, nil),
        (158, 4), (162, 4.1), (166, 4.2), (170, 4.3), (174, 4.4), (178, 4.5), (182, 4.6), (186, 4.7),
        (190, 4.8), (194, 4.9), (198, 5)
    ]

    private static let stallAlertIdentifier = Alert.Identifier(
        managerIdentifier: "Medtrum",
        alertIdentifier: "com.nightscout.medtrumkit.bolus-stalled"
    )

    private var stallAlerts: [Alert] {
        delegate.alerts.filter { $0.identifier.alertIdentifier.hasPrefix("com.nightscout.medtrumkit.bolus-stalled") }
    }

    private var stallRetractions: [Alert.Identifier] {
        delegate.retractedAlerts.filter { $0.alertIdentifier.hasPrefix("com.nightscout.medtrumkit.bolus-stalled") }
    }

    private var stallEvents: [NewPumpEvent] {
        delegate.batches.flatMap(\.events).filter { $0.type == .alarm && $0.alarmType == .other("Bolus delivery stalled") }
    }

    private var stallNote: UncertainDelivery? {
        pumpManager.state.uncertainDeliveries.first { $0.stalledFor != nil }
    }

    private func startBolus(_ units: Double, record: Int = 123) {
        let body = UInt64(record).toData(length: 2) + UInt64(236).toData(length: 2) +
            Self.patchTime(397_000_000).toMedtrumSeconds()
        link.script(CommandType.SET_BOLUS, .fragments(PatchBytes.answer(command: CommandType.SET_BOLUS, body: body)))
        XCTAssertNil(commandBolus(units))
        XCTAssertEqual(pumpManager.state.bolusState, .inProgress)
    }

    private func makeBolusManager() {
        makeManager(activePatchState(patchId: 236, scheduledRate: 0.6, sequence: 122, reservoir: 168.6))
    }

    private func progressHex(_ delivered: Double) -> String {
        "200200" + "00" + UInt64((delivered / 0.05).rounded()).toData(length: 2).hexEncodedString()
    }

    private func notifyProgress(_ delivered: Double) {
        link.notify(progressHex(delivered))
        settle()
    }

    private func notifyCompletion(_ delivered: Double) {
        link.notify("200200" + "80" + UInt64((delivered / 0.05).rounded()).toData(length: 2).hexEncodedString())
        settle()
    }

    private func notifyNoProgress() {
        link.notify("200000")
        settle()
    }

    private func steps(from: Double, to: Double, every: TimeInterval) {
        var delivered = from
        while delivered < to - 0.001 {
            advanceClock(by: every)
            delivered += 0.1
            notifyProgress(delivered)
        }
    }

    private func replay(_ timeline: [(TimeInterval, Double?)]) -> [TimeInterval] {
        var at: TimeInterval = 0
        var warnedAt: [TimeInterval] = []
        for (offset, delivered) in timeline {
            advanceClock(by: offset - at)
            at = offset
            let before = stallAlerts.count
            if let delivered {
                notifyProgress(delivered)
            } else {
                notifyNoProgress()
            }
            if stallAlerts.count > before {
                warnedAt.append(offset)
            }
        }
        return warnedAt
    }

    // MARK: The two replays

    func testTheStallOfTheIncidentIsWarnedOfOnceBeforeThePatchsAlarm() throws {
        makeBolusManager()
        startBolus(5.0)

        XCTAssertEqual(replay(Self.stalledBolus), [171])
        let alert = try XCTUnwrap(stallAlerts.first)
        XCTAssertEqual(alert.identifier, Self.stallAlertIdentifier, "fixed: a host's catalog gives it its tone")
        XCTAssertEqual(alert.interruptionLevel, .critical, "not muted by a snooze: the patch raises nothing for it")
        XCTAssertEqual(alert.foregroundContent?.title, "Bolus delivery stalled")
        XCTAssertTrue(alert.foregroundContent?.body.contains(3.5.formatted()) == true, alert.foregroundContent?.body ?? "-")
        XCTAssertTrue(alert.foregroundContent?.body.contains("32 s") == true, alert.foregroundContent?.body ?? "-")
        XCTAssertEqual(pumpManager.state.bolusState, .inProgress, "a warning only")
        XCTAssertEqual(delegate.batches.flatMap(\.events).filter { $0.type == .alarm }.count, 1)
        let event = try XCTUnwrap(stallEvents.first)
        XCTAssertEqual(event.title, "Alert: Bolus stalled")
        XCTAssertNil(event.dose)
        XCTAssertEqual(reports(of: .bolus).last?.programmedUnits ?? 0, 5.0, accuracy: 0.001)

        let note = try XCTUnwrap(stallNote)
        XCTAssertEqual(note.cause, .stalled)
        XCTAssertEqual(note.stalledFor ?? 0, 40, accuracy: 1, "139 s to 179 s, the longest")
        XCTAssertEqual(uncertain.first?.phase, .countedInFull)

        notifyCompletion(5.0)
        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertEqual(stallAlerts.count, 1)
        XCTAssertEqual(stallRetractions, [], "completed in full, never at the patch's pace again")
        XCTAssertEqual(stallEvents.count, 1, "not again for the same bolus")
        XCTAssertEqual(stallNote?.stallResumed, false)
        XCTAssertEqual(reports(of: .bolus).last?.deliveredUnits ?? 0, 5.0, accuracy: 0.001, "counted as the patch says")
    }

    func testANormalFiveUnitBolusIsNeverWarnedOf() {
        makeBolusManager()
        startBolus(5.0)

        XCTAssertEqual(replay(Self.normalBolus), [])
        notifyCompletion(5.0)

        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertTrue(stallAlerts.isEmpty)
        XCTAssertTrue(stallRetractions.isEmpty)
        XCTAssertTrue(pumpManager.state.uncertainDeliveries.isEmpty)
    }

    // MARK: What it is told by

    func testAStallWithNothingButStepsIsWarnedOfOnTheLateStep() throws {
        makeBolusManager()
        startBolus(2.0)
        steps(from: 0, to: 0.5, every: 4)

        advanceClock(by: 40)
        notifyProgress(0.6)

        XCTAssertEqual(stallAlerts.count, 1)
        XCTAssertTrue(stallAlerts.first?.foregroundContent?.body.contains("past \(0.5.formatted()) U") == true)
        XCTAssertEqual(try XCTUnwrap(stallNote?.stalledFor), 40, accuracy: 1)

        steps(from: 0.6, to: 1.0, every: 30)
        XCTAssertEqual(stallAlerts.count, 1, "once per bolus")
    }

    func testALinkGapIsNotAStall() {
        makeBolusManager()
        startBolus(3.0)
        steps(from: 0, to: 0.3, every: 4)

        advanceClock(by: 40)
        link.deliverFullStatus(notification: progressHex(1.0), duringReconnect: true)
        settle()
        steps(from: 1.0, to: 1.4, every: 4)

        advanceClock(by: 70)
        notifyProgress(2.4)
        steps(from: 2.4, to: 2.9, every: 4)
        notifyCompletion(3.0)

        XCTAssertTrue(stallAlerts.isEmpty)
        XCTAssertTrue(pumpManager.state.uncertainDeliveries.isEmpty)
    }

    func testAnInvalidStatusIsNoAnswer() {
        makeBolusManager()
        startBolus(2.0)
        steps(from: 0, to: 0.3, every: 4)

        for index in 1 ... 11 {
            advanceClock(by: 8)
            link.notify(index.isMultiple(of: 2) ? "20020000" : "2002004c04")
            settle()
        }
        XCTAssertTrue(stallAlerts.isEmpty, "not the patch answering")

        advanceClock(by: 4)
        notifyProgress(0.4)
        XCTAssertTrue(stallAlerts.isEmpty, "nothing usable heard for 92 s: the link's")
    }

    func testASmallSMBIsNeverJudged() {
        makeBolusManager()
        startBolus(0.3)
        notifyProgress(0.1)
        for _ in 1 ... 5 {
            advanceClock(by: 8)
            notifyNoProgress()
        }
        notifyCompletion(0.3)

        XCTAssertTrue(stallAlerts.isEmpty)
        XCTAssertTrue(pumpManager.state.uncertainDeliveries.isEmpty)
    }

    // MARK: How it ends

    func testAStallThatGoesOnAtThePatchsPaceToItsEndIsRetractedAndNoted() throws {
        makeBolusManager()
        startBolus(2.0)
        steps(from: 0, to: 0.5, every: 4)
        for _ in 1 ... 4 {
            advanceClock(by: 8)
            notifyNoProgress()
        }
        XCTAssertEqual(stallAlerts.count, 1, "32 s without a step")

        advanceClock(by: 2)
        notifyProgress(0.6)
        steps(from: 0.6, to: 1.9, every: 4)
        advanceClock(by: 4)
        notifyCompletion(2.0)

        XCTAssertEqual(stallAlerts.count, 1)
        XCTAssertEqual(stallRetractions, stallAlerts.map(\.identifier))
        XCTAssertEqual(stallEvents.count, 1, "the record that a stall was seen: none on its retraction, none taken back")
        let note = try XCTUnwrap(stallNote)
        XCTAssertTrue(note.stallResumed)
        XCTAssertEqual(note.stalledFor ?? 0, 34, accuracy: 1)
        XCTAssertEqual(uncertain.first?.cause, .stalled)

        let notice = MedtrumKitSettingsViewModel(nil, {}, { _ in }, {}, {}, {}, {}, {}, {}, {}, {})
            .notice(for: note, phase: pumpManager.state.phase(of: note))
        XCTAssertTrue(notice.cause.hasPrefix("Delivered slowly: up to 34 s"), notice.cause)
    }

    func testAStallThatEndsShortIsRetracted() {
        makeBolusManager()
        startBolus(2.0)
        steps(from: 0, to: 1.0, every: 4)
        advanceClock(by: 30)
        notifyNoProgress()
        XCTAssertEqual(stallAlerts.count, 1)

        advanceClock(by: 4)
        notifyCompletion(1.0)

        XCTAssertEqual(stallRetractions, stallAlerts.map(\.identifier))
        XCTAssertEqual(stallNote?.stallResumed, false)
        XCTAssertEqual(reports(of: .bolus).last?.deliveredUnits ?? 0, 1.0, accuracy: 0.001)
    }

    func testAnOcclusionAfterAStallRetractsItsWarning() {
        makeBolusManager()
        startBolus(2.0)
        steps(from: 0, to: 1.5, every: 4)
        advanceClock(by: 30)
        notifyNoProgress()
        steps(from: 1.5, to: 1.9, every: 30)
        advanceClock(by: 30)
        notifyCompletion(2.0)
        XCTAssertEqual(stallAlerts.count, 1)
        XCTAssertEqual(stallRetractions, [], "not at the patch's pace")

        advanceClock(by: 205)
        link.notify("600000")
        settle()

        XCTAssertEqual(stallRetractions, stallAlerts.map(\.identifier))
        XCTAssertEqual(
            delegate.alerts.last?.identifier.alertIdentifier,
            MedtrumAlert.occlusionNotification.alert.identifier.alertIdentifier
        )
        XCTAssertEqual(delegate.alerts.last?.interruptionLevel, .timeSensitive, "the stall's alone is critical")
    }

    func testNoStallWarningAfterThePatchsOwnAlarm() {
        makeBolusManager()
        startBolus(2.0)
        steps(from: 0, to: 0.5, every: 4)

        advanceClock(by: 4)
        link.notify("600000")
        settle()
        for _ in 1 ... 5 {
            advanceClock(by: 8)
            notifyNoProgress()
        }

        XCTAssertEqual(
            delegate.alerts.map(\.identifier.alertIdentifier),
            [MedtrumAlert.occlusionNotification.alert.identifier.alertIdentifier]
        )
        XCTAssertNotNil(pumpManager.state.bolusDose, "still running as far as is known")
        XCTAssertNil(stallNote, "not noted either")
    }

    func testNoStallWarningAfterThePatchsOwnAlarmSeenBeforeAnyWatch() throws {
        makeBolusManager()
        startBolus(3.0)
        steps(from: 0, to: 0.5, every: 4)

        try restart(from: delegate.savedState)
        pumpManager.state.isConnected = true
        XCTAssertNil(pumpManager.bolusStallWatch)
        advanceClock(by: 4)
        link.notify("600000")
        settle()
        XCTAssertNotNil(pumpManager.bolusStallWatch, "built on the alarm's status")

        advanceClock(by: 4)
        notifyProgress(0.6)
        for _ in 1 ... 5 {
            advanceClock(by: 8)
            notifyNoProgress()
        }

        XCTAssertEqual(
            delegate.alerts.map(\.identifier.alertIdentifier),
            [MedtrumAlert.occlusionNotification.alert.identifier.alertIdentifier]
        )
        XCTAssertNotNil(pumpManager.state.bolusDose, "still running as far as is known")
        XCTAssertNil(stallNote)
    }

    func testAStalledBolusWhoseEndIsNotSeenStaysWarnedOf() throws {
        makeBolusManager()
        startBolus(2.0)
        steps(from: 0, to: 0.5, every: 4)
        advanceClock(by: 30)
        notifyNoProgress()
        XCTAssertEqual(stallAlerts.count, 1)

        advanceClock(by: 7 * Self.minute)
        link.deliverFullStatus(notification: "200000", duringReconnect: false)
        settle()

        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertNil(pumpManager.bolusStallWatch)
        XCTAssertEqual(stallAlerts.count, 1)
        XCTAssertEqual(stallRetractions, [])
        let note = try XCTUnwrap(stallNote)
        XCTAssertEqual(note.cause, .endNotSeen, "the later cause")
        XCTAssertEqual(note.stalledFor ?? 0, 30, accuracy: 1)
    }

    func testADeactivationRetractsTheStallWarning() throws {
        makeBolusManager()
        startBolus(2.0)
        steps(from: 0, to: 0.5, every: 4)
        advanceClock(by: 30)
        notifyNoProgress()
        XCTAssertEqual(stallAlerts.count, 1)

        pumpManager.forceDeactivatePatch()
        settle()

        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertNil(pumpManager.bolusStallWatch)
        XCTAssertEqual(stallRetractions, stallAlerts.map(\.identifier))
        let note = try XCTUnwrap(stallNote)
        XCTAssertEqual(note.cause, .patchDeactivated)
        XCTAssertNotNil(note.stalledFor)
    }

    // MARK: Restarts, and one per bolus

    func testARestartMidBolusIsNotAStall() throws {
        makeBolusManager()
        startBolus(3.0)
        steps(from: 0, to: 0.5, every: 4)

        try restart(from: delegate.savedState)
        pumpManager.state.isConnected = true
        advanceClock(by: 40)
        link.deliverFullStatus(notification: progressHex(0.6), duringReconnect: true)
        settle()
        advanceClock(by: 4)
        notifyProgress(0.7)
        XCTAssertTrue(stallAlerts.isEmpty, "the restart's gap")
        XCTAssertEqual(pumpManager.state.bolusDose?.snapshot.lastProgressUnits ?? 0, 0.7, accuracy: 0.001)

        for _ in 1 ... 4 {
            advanceClock(by: 8)
            notifyNoProgress()
        }
        XCTAssertEqual(stallAlerts.count, 1, "judged again once heard from")
    }

    func testAStandingStallWarningSurvivesTheBolusesAfterIt() {
        makeBolusManager()
        startBolus(1.0)
        steps(from: 0, to: 0.3, every: 4)
        advanceClock(by: 30)
        notifyNoProgress()
        notifyCompletion(1.0)
        XCTAssertEqual(stallAlerts.count, 1)

        Thread.sleep(forTimeInterval: 1.05)
        advanceClock(by: 5 * Self.minute)
        startBolus(0.2, record: 124)
        notifyProgress(0.1)
        advanceClock(by: 4)
        notifyCompletion(0.2)

        Thread.sleep(forTimeInterval: 1.05)
        advanceClock(by: Self.minute)
        startBolus(2.0, record: 125)
        steps(from: 0, to: 1.9, every: 4)
        advanceClock(by: 4)
        notifyCompletion(2.0)

        XCTAssertNil(pumpManager.state.bolusDose)
        XCTAssertEqual(stallRetractions, [], "still warned of")
        XCTAssertEqual(stallAlerts.count, 1)
        XCTAssertEqual(stallEvents.count, 1)
    }

    func testAStallOfALaterBolusRetractsTheStandingWarningThenIssuesItAgain() {
        makeBolusManager()
        startBolus(1.0)
        steps(from: 0, to: 0.3, every: 4)
        advanceClock(by: 30)
        notifyNoProgress()
        notifyCompletion(1.0)
        XCTAssertEqual(stallRetractions, [], "completed in full stalled: still warned of")

        Thread.sleep(forTimeInterval: 1.05)
        startBolus(1.0, record: 124)
        steps(from: 0, to: 0.3, every: 4)
        XCTAssertEqual(stallRetractions, [], "not as it starts")
        advanceClock(by: 30)
        notifyNoProgress()

        let stall = Self.stallAlertIdentifier
        XCTAssertEqual(
            delegate.alertActions.filter { $0 == .issued(stall) || $0 == .retracted(stall) },
            [.issued(stall), .retracted(stall), .issued(stall)],
            "retracted just before it is issued again"
        )
        XCTAssertEqual(stallAlerts.count, 2)
        XCTAssertEqual(stallEvents.count, 2)
        XCTAssertEqual(Set(stallEvents.map(\.raw)).count, 2, "two events to the host, not one")
        XCTAssertEqual(pumpManager.state.uncertainDeliveries.filter { $0.cause == .stalled }.count, 2)
    }

    func testAStallOfALaterBolusConfirmedByAStepIssuesTheWarningAgain() {
        makeBolusManager()
        startBolus(1.0)
        steps(from: 0, to: 0.3, every: 4)
        advanceClock(by: 30)
        notifyNoProgress()
        notifyCompletion(1.0)

        Thread.sleep(forTimeInterval: 1.05)
        link.script(CommandType.SET_BOLUS, .timeout)
        XCTAssertTrue(isUncertainDelivery(commandBolus(1.0)))
        settle()
        steps(from: 0, to: 0.3, every: 4)
        XCTAssertEqual(stallRetractions, [])
        advanceClock(by: 30)
        notifyNoProgress()

        XCTAssertEqual(stallRetractions, [Self.stallAlertIdentifier])
        XCTAssertEqual(stallAlerts.count, 2)
        XCTAssertEqual(stallEvents.count, 2)
    }

    func testARestartDoesNotRetractTheStallWarningOfTheRunningBolus() throws {
        makeBolusManager()
        startBolus(3.0)
        steps(from: 0, to: 0.5, every: 4)
        advanceClock(by: 30)
        notifyNoProgress()
        XCTAssertEqual(stallAlerts.count, 1)

        try restart(from: delegate.savedState)
        pumpManager.state.isConnected = true
        advanceClock(by: 4)
        notifyProgress(0.6)
        advanceClock(by: 4)
        notifyProgress(0.7)

        XCTAssertNotNil(pumpManager.bolusStallWatch)
        XCTAssertEqual(stallRetractions, [])
        XCTAssertEqual(stallAlerts.count, 0, "warned of in the run before: not again")
        XCTAssertTrue(stallEvents.isEmpty)
    }

    func testAlarmEventsOfOneKindAreEachTheirOwn() throws {
        let first = Date(timeIntervalSince1970: 1_800_000_000)
        let later = first.addingTimeInterval(3 * 86400)
        let occlusion = try XCTUnwrap(NewPumpEvent.alert(type: .occlusionNotification, date: first))
        let again = try XCTUnwrap(NewPumpEvent.alert(type: .occlusionNotification, date: later))

        XCTAssertNotEqual(occlusion.raw, again.raw)
        XCTAssertEqual(occlusion.date, first)
        XCTAssertEqual(occlusion.raw, NewPumpEvent.alert(type: .occlusionNotification, date: first)?.raw, "the same occurrence")
        XCTAssertEqual(occlusion.alarmType, .occlusion)

        let stall = try XCTUnwrap(NewPumpEvent.alert(type: .bolusStalled(delivered: 3.5, units: 5, stalledFor: 32), date: first))
        XCTAssertEqual(stall.alarmType, .other("Bolus delivery stalled"))
        XCTAssertNotEqual(stall.raw, occlusion.raw)
        XCTAssertNil(NewPumpEvent.alert(type: .lowReservoir(level: 20), date: first), "a warning, not an alarm")
    }
}
