import LoopKit
@testable import MedtrumKit
import XCTest

extension ManagerBolusScenarioTests {
    // MARK: - A bolus record matching no dose of ours

    func testBolusRecordMatchingNoDoseOfOursIsToldOfOnce() throws {
        let state = activePatchState(patchId: 236, scheduledRate: 0.6, sequence: 123, reservoir: 168.6)
        state.syncedSequenceNumber = 122
        makeManager(state)
        let start = pumpManager.state.pumpTime.addingTimeInterval(-10 * Self.minute)
        let record = PatchBytes.bolusRecord(sequence: 123, patchId: 236, start: start, amount: 1.0, delivered: 1.0)

        link.script(CommandType.GET_RECORD, record)
        syncRecords()
        XCTAssertEqual(pumpManager.recordStore.records.first { $0.id == 123 }?.outcome, "unmatched")
        XCTAssertTrue(reports(of: .bolus).isEmpty, "not imported")
        XCTAssertEqual(delegate.alerts.count, 1)
        let alert = try XCTUnwrap(delegate.alerts.first)
        XCTAssertTrue(alert.identifier.alertIdentifier.hasPrefix("com.nightscout.medtrumkit.bolus-not-counted"))
        XCTAssertEqual(alert.foregroundContent?.body.contains("a bolus of 1 U delivered at"), true)

        pumpManager.state.syncedSequenceNumber = 122
        link.script(CommandType.GET_RECORD, record)
        syncRecords()
        XCTAssertEqual(delegate.alerts.count, 1, "told of once")

        try restart(from: delegate.savedState)
        pumpManager.state.syncedSequenceNumber = 122
        link.script(CommandType.GET_RECORD, record)
        syncRecords()
        XCTAssertEqual(pumpManager.recordStore.records.first { $0.id == 123 }?.outcome, "unmatched")
        XCTAssertEqual(delegate.alerts.count, 0, "told of before the restart")
    }

    func testBolusRecordMatchingNoDoseOfOursThatDeliveredNothingOrPredatesThePatchIsNotToldOf() {
        let state = activePatchState(patchId: 236, scheduledRate: 0.6, sequence: 124, reservoir: 168.6)
        state.syncedSequenceNumber = 122
        state.sessionStartSequence = 123
        makeManager(state)
        let start = pumpManager.state.pumpTime.addingTimeInterval(-10 * Self.minute)

        link.script(CommandType.GET_RECORD, PatchBytes.bolusRecord(sequence: 123, patchId: 236, start: start, amount: 1.0, delivered: 1.0))
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 124, patchId: 236, start: start.addingTimeInterval(60), amount: 1.0, delivered: 0)
        )
        syncRecords()

        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 124)
        XCTAssertEqual(pumpManager.recordStore.records.filter { $0.outcome == "unmatched" }.count, 2)
        XCTAssertEqual(delegate.alerts.count, 0)
    }

    func testRecordOfAnUnansweredBolusReadAgainIsNotToldOf() throws {
        let started = try takeOverUnansweredBolusAndEndItAtItsDeadline()
        link.notify("20000138" + "03f700")
        settle()
        let record = PatchBytes.bolusRecord(
            sequence: 824,
            patchId: 247,
            start: Date.fromMedtrumSeconds(0x17CC_31CB).addingTimeInterval(2),
            amount: 0.3,
            delivered: 0.3
        )
        link.script(CommandType.GET_RECORD, record)
        syncRecords()
        assertOneFinal(of: started)
        XCTAssertTrue(pumpManager.state.awaitingRecord.isEmpty, "the host stored the final")

        pumpManager.state.syncedSequenceNumber = 823
        link.script(CommandType.GET_RECORD, record)
        syncRecords()

        XCTAssertEqual(pumpManager.recordStore.records.first { $0.id == 824 }?.outcome, "answered bolus finalized already")
        assertOneFinal(of: started)
        XCTAssertEqual(delegate.alerts.count, 0)
    }

    func testRecordOfABolusFinalFromOurEstimateIsNotToldOf() throws {
        let started = try takeOverUnansweredBolusAndEndItAtItsDeadline(confirmingRecords: false)
        advanceClock(by: 60 * Self.minute)
        syncRecords()
        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 0.3, accuracy: 0.001)
        XCTAssertEqual(delegate.alerts.map(\.identifier.alertIdentifier), ["com.nightscout.medtrumkit.bolus-counted-as-delivered"])
        XCTAssertEqual(pumpManager.state.bolusesFinalWithoutRecord.count, 1)

        link.notify("20000138" + "03f700")
        settle()
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(
                sequence: 824,
                patchId: 247,
                start: Date.fromMedtrumSeconds(0x17CC_31CB).addingTimeInterval(2),
                amount: 0.3,
                delivered: 0.3
            )
        )
        syncRecords()

        XCTAssertEqual(pumpManager.recordStore.records.first { $0.id == 824 }?.outcome, "unmatched")
        XCTAssertEqual(delegate.alerts.count, 1, "nothing more")
        XCTAssertTrue(pumpManager.state.bolusesFinalWithoutRecord.isEmpty, "it explained one record")
    }

    // MARK: - The record of a bolus final from our estimate, read after all

    func testCancelledBolusFinalFromOurEstimateBelowItsRecordIsToldOfOnce() throws {
        let cancelled = cancelBolusAndFinalizeItFromOurEstimate(progress: "2022100002005c090000000000")
        XCTAssertEqual(finals(of: cancelled).last?.deliveredUnits ?? 0, 0.1, accuracy: 0.001)
        XCTAssertEqual(pumpManager.state.bolusesFinalWithoutRecord.first?.recordSequence, 490)

        readRecordOfTheCancelledBolusAgain(delivered: 0.5)
        XCTAssertEqual(pumpManager.recordStore.records.first { $0.id == 490 }?.outcome, "answered bolus finalized already")
        XCTAssertEqual(delegate.alerts.count, 1)
        let alert = try XCTUnwrap(delegate.alerts.first)
        XCTAssertTrue(alert.identifier.alertIdentifier.hasPrefix("com.nightscout.medtrumkit.bolus-miscounted"))
        XCTAssertEqual(alert.foregroundContent?.title, "Bolus not fully counted")
        XCTAssertEqual(alert.foregroundContent?.body.contains("show \(0.5.formatted()) U delivered"), true)
        XCTAssertEqual(alert.foregroundContent?.body.contains("the app counted \(0.1.formatted()) U. Add the \(0.4.formatted()) U missing manually."), true)
        XCTAssertTrue(pumpManager.state.bolusesFinalWithoutRecord.isEmpty, "it explained its record")

        readRecordOfTheCancelledBolusAgain(delivered: 0.5)
        XCTAssertEqual(delegate.alerts.count, 1, "told of once")
        assertOneFinal(of: cancelled)
    }

    func testCancelledBolusFinalFromOurEstimateAtItsRecordsAmountIsNotToldOf() {
        let cancelled = cancelBolusAndFinalizeItFromOurEstimate(progress: "2022100002005c090000000000")
        readRecordOfTheCancelledBolusAgain(delivered: 0.1)
        XCTAssertEqual(delegate.alerts.count, 0)
        XCTAssertTrue(pumpManager.state.bolusesFinalWithoutRecord.isEmpty, "it explained its record")
        assertOneFinal(of: cancelled)
    }

    func testZeroDeliveredRecordOfABolusFinalFromOurEstimateIsTakenOffSilently() {
        let cancelled = cancelBolusAndFinalizeItFromOurEstimate(progress: nil)
        XCTAssertEqual(finals(of: cancelled).last?.deliveredUnits ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(pumpManager.state.bolusesFinalWithoutRecord.count, 1)

        readRecordOfTheCancelledBolusAgain(delivered: 0)
        XCTAssertEqual(delegate.alerts.count, 0)
        XCTAssertTrue(pumpManager.state.bolusesFinalWithoutRecord.isEmpty)
    }

    func testRecordOfABolusCountedInFullThatDeliveredLessIsToldOfOnce() throws {
        let started = try takeOverUnansweredBolusAndEndItAtItsDeadline(confirmingRecords: false)
        advanceClock(by: 60 * Self.minute)
        syncRecords()
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 0.3, accuracy: 0.001, "counted in full")
        XCTAssertEqual(delegate.alerts.map(\.identifier.alertIdentifier), ["com.nightscout.medtrumkit.bolus-counted-as-delivered"])

        link.notify("20000138" + "03f700")
        settle()
        let record = PatchBytes.bolusRecord(
            sequence: 824,
            patchId: 247,
            start: Date.fromMedtrumSeconds(0x17CC_31CB).addingTimeInterval(2),
            amount: 0.3,
            delivered: 0.1
        )
        link.script(CommandType.GET_RECORD, record)
        syncRecords()

        XCTAssertEqual(delegate.alerts.count, 2)
        let alert = try XCTUnwrap(delegate.alerts.last)
        XCTAssertTrue(alert.identifier.alertIdentifier.hasPrefix("com.nightscout.medtrumkit.bolus-miscounted"))
        XCTAssertEqual(alert.foregroundContent?.title, "Bolus counted too high")
        XCTAssertEqual(alert.foregroundContent?.body.contains("Insulin on board is overstated by \(0.2.formatted()) U."), true)

        pumpManager.state.syncedSequenceNumber = 823
        link.script(CommandType.GET_RECORD, record)
        syncRecords()
        XCTAssertEqual(delegate.alerts.count, 2, "told of once")
    }

    func testRecordOfABolusCountedInFullThatDeliveredNothingIsToldOf() throws {
        let started = try takeOverUnansweredBolusAndEndItAtItsDeadline(confirmingRecords: false)
        advanceClock(by: 60 * Self.minute)
        syncRecords()
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 0.3, accuracy: 0.001, "counted in full")
        XCTAssertEqual(pumpManager.state.bolusesFinalWithoutRecord.count, 1)

        link.notify("20000138" + "03f700")
        settle()
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(
                sequence: 824,
                patchId: 247,
                start: Date.fromMedtrumSeconds(0x17CC_31CB).addingTimeInterval(2),
                amount: 0.3,
                delivered: 0
            )
        )
        syncRecords()

        XCTAssertTrue(pumpManager.state.bolusesFinalWithoutRecord.isEmpty, "it explained its record")
        XCTAssertEqual(delegate.alerts.count, 2)
        XCTAssertEqual(delegate.alerts.last?.foregroundContent?.body.contains("Insulin on board is overstated by \(0.3.formatted()) U."), true)
    }

    // MARK: - A record that could be that of a bolus whose answer was lost

    func testPossibleRecordOfAnUnansweredBolusFinalFromOurEstimateIsTakenForItsRecord() {
        startUnansweredBolus()
        let started = delegate.batches.first?.events.first?.dose
        let patchSentAt = pumpManager.state.pumpTime
        endUnansweredBolusAtItsDeadline()

        link.notify("200001" + "3803f700")
        settle()
        let record = PatchBytes.bolusRecord(
            sequence: 824,
            patchId: 247,
            start: patchSentAt.addingTimeInterval(5 * Self.minute),
            amount: 0.3,
            delivered: 0.3
        )
        link.script(CommandType.GET_RECORD, record)
        syncRecords()
        XCTAssertEqual(pumpManager.recordStore.records.first { $0.id == 824 }?.outcome, "unmatched")
        XCTAssertEqual(delegate.alerts.count, 0, "it could be ours")
        XCTAssertEqual(pumpManager.state.possibleBolusRecords.map(\.sequence), [824])

        advanceClock(by: 15 * Self.minute)
        syncRecords()
        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 0.3, accuracy: 0.001, "counted in full")
        XCTAssertEqual(delegate.alerts.map(\.identifier.alertIdentifier), ["com.nightscout.medtrumkit.bolus-counted-as-delivered"])
        XCTAssertTrue(pumpManager.state.possibleBolusRecords.isEmpty)
        XCTAssertEqual(pumpManager.state.bolusesFinalWithoutRecord.count, 1, "kept all the same: 824 may be another's")

        pumpManager.state.syncedSequenceNumber = 823
        link.script(CommandType.GET_RECORD, record)
        syncRecords()
        XCTAssertEqual(delegate.alerts.count, 1, "nothing more")
    }

    func testPossibleRecordOfAnUnansweredBolusFinalByItsOwnRecordIsToldOf() throws {
        startUnansweredBolus()
        let started = delegate.batches.first?.events.first?.dose
        let patchSentAt = pumpManager.state.pumpTime
        endUnansweredBolusAtItsDeadline()

        link.notify("200001" + "3803f700")
        settle()
        let possible = PatchBytes.bolusRecord(
            sequence: 824,
            patchId: 247,
            start: patchSentAt.addingTimeInterval(5 * Self.minute),
            amount: 0.3,
            delivered: 0.3
        )
        link.script(CommandType.GET_RECORD, possible)
        syncRecords()
        XCTAssertEqual(delegate.alerts.count, 0, "it could be ours")

        link.notify("200001" + "3903f700")
        settle()
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 825, patchId: 247, start: patchSentAt.addingTimeInterval(1), amount: 0.3, delivered: 0.3)
        )
        syncRecords()
        assertOneFinal(of: started)
        XCTAssertEqual(pumpManager.recordStore.records.first { $0.id == 825 }?.outcome?.hasPrefix("finalized bolus"), true)

        XCTAssertEqual(delegate.alerts.count, 1)
        let alert = try XCTUnwrap(delegate.alerts.first)
        XCTAssertTrue(alert.identifier.alertIdentifier.hasPrefix("com.nightscout.medtrumkit.bolus-not-counted"))
        XCTAssertTrue(pumpManager.state.possibleBolusRecords.isEmpty)

        pumpManager.state.syncedSequenceNumber = 823
        link.script(CommandType.GET_RECORD, possible)
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 825, patchId: 247, start: patchSentAt.addingTimeInterval(1), amount: 0.3, delivered: 0.3)
        )
        syncRecords()
        XCTAssertEqual(delegate.alerts.count, 1, "told of once")
    }

    func testOwnRecordOfABolusAPossibleRecordWasTakenForTellsOfThatOne() throws {
        let (started, patchSentAt) = try takePossibleRecordAndReadTheBolussOwn(possibleDelivered: 0.3, ownDelivered: 0.3)
        XCTAssertEqual(pumpManager.recordStore.records.first { $0.id == 825 }?.outcome, "unmatched")
        XCTAssertTrue(pumpManager.state.bolusesFinalWithoutRecord.isEmpty, "it explained its own record")
        XCTAssertEqual(delegate.alerts.count, 2)
        try assertToldOfNotCounted(delegate.alerts.last, 0.3)

        pumpManager.state.syncedSequenceNumber = 823
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 824, patchId: 247, start: patchSentAt.addingTimeInterval(5 * Self.minute), amount: 0.3, delivered: 0.3)
        )
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 825, patchId: 247, start: patchSentAt.addingTimeInterval(1), amount: 0.3, delivered: 0.3)
        )
        syncRecords()
        XCTAssertEqual(delegate.alerts.count, 2, "told of once")
        assertOneFinal(of: started)
    }

    func testOwnRecordOfABolusAPossibleRecordThatDeliveredLessWasTakenForTellsOfThatOne() throws {
        let (started, _) = try takePossibleRecordAndReadTheBolussOwn(possibleDelivered: 0.1, ownDelivered: 0.3) {
            XCTAssertEqual(self.delegate.alerts.count, 2)
            XCTAssertTrue(
                self.delegate.alerts.contains { $0.identifier.alertIdentifier.hasPrefix("com.nightscout.medtrumkit.bolus-miscounted") },
                "by 824's numbers"
            )
        }
        XCTAssertEqual(delegate.alerts.count, 3)
        try assertToldOfNotCounted(delegate.alerts.last, 0.1)
        assertOneFinal(of: started)
    }

    func testOwnRecordAtWhatTheRecordTakenForItDeliveredIsNotComparedAgain() throws {
        let (started, _) = try takePossibleRecordAndReadTheBolussOwn(possibleDelivered: 0.1, ownDelivered: 0.1) {
            XCTAssertEqual(self.delegate.alerts.count, 2)
        }
        XCTAssertEqual(delegate.alerts.count, 3, "no second miscount")
        XCTAssertEqual(delegate.alerts.filter { $0.identifier.alertIdentifier.hasPrefix("com.nightscout.medtrumkit.bolus-miscounted") }.count, 1)
        try assertToldOfNotCounted(delegate.alerts.last, 0.1)
        assertOneFinal(of: started)
    }

    private func takePossibleRecordAndReadTheBolussOwn(
        possibleDelivered: Double,
        ownDelivered: Double,
        afterTheTake: () -> Void = {}
    ) throws -> (started: DoseEntry?, patchSentAt: Date) {
        startUnansweredBolus()
        let started = delegate.batches.first?.events.first?.dose
        let patchSentAt = pumpManager.state.pumpTime
        endUnansweredBolusAtItsDeadline()

        link.notify("200001" + "3803f700")
        settle()
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 824, patchId: 247, start: patchSentAt.addingTimeInterval(5 * Self.minute), amount: 0.3, delivered: possibleDelivered)
        )
        syncRecords()
        XCTAssertEqual(delegate.alerts.count, 0, "it could be ours")
        advanceClock(by: 15 * Self.minute)
        syncRecords()
        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 0.3, accuracy: 0.001, "counted in full")
        XCTAssertTrue(delegate.alerts.contains { $0.identifier.alertIdentifier == "com.nightscout.medtrumkit.bolus-counted-as-delivered" })
        XCTAssertEqual(pumpManager.state.bolusesFinalWithoutRecord.first?.taken?.sequence, 824)
        afterTheTake()
        let toldAtTheTake = delegate.alerts.count

        link.notify("200001" + "3903f700")
        settle()
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 825, patchId: 247, start: patchSentAt.addingTimeInterval(1), amount: 0.3, delivered: ownDelivered)
        )
        syncRecords()
        XCTAssertEqual(delegate.alerts.count, toldAtTheTake + 1, "824, once")
        XCTAssertTrue(pumpManager.state.bolusesFinalWithoutRecord.isEmpty, "it explained its own record")
        return (started, patchSentAt)
    }

    private func assertToldOfNotCounted(_ alert: Alert?, _ units: Double, file: StaticString = #filePath, line: UInt = #line) throws {
        let alert = try XCTUnwrap(alert, file: file, line: line)
        XCTAssertTrue(alert.identifier.alertIdentifier.hasPrefix("com.nightscout.medtrumkit.bolus-not-counted"), file: file, line: line)
        XCTAssertEqual(
            alert.foregroundContent?.body.contains("a bolus of \(units.formatted()) U delivered"),
            true,
            file: file,
            line: line
        )
    }

    func testPossibleRecordThatFinalizesItsBolusWhenReadAgainIsNotToldOf() {
        startUnansweredBolus()
        let started = delegate.batches.first?.events.first?.dose
        let patchSentAt = pumpManager.state.pumpTime
        endUnansweredBolusAtItsDeadline()

        link.notify("200001" + "3803f700")
        settle()
        let record = PatchBytes.bolusRecord(
            sequence: 824,
            patchId: 247,
            start: patchSentAt.addingTimeInterval(5 * Self.minute),
            amount: 0.3,
            delivered: 0.3
        )
        link.script(CommandType.GET_RECORD, record)
        syncRecords()
        XCTAssertEqual(pumpManager.state.possibleBolusRecords.map(\.sequence), [824])
        XCTAssertEqual(finals(of: started).count, 0)

        pumpManager.state.pumpTime = pumpManager.state.pumpTime.addingTimeInterval(5 * Self.minute)
        pumpManager.state.syncedSequenceNumber = 823
        link.script(CommandType.GET_RECORD, record)
        syncRecords()

        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 0.3, accuracy: 0.001)
        XCTAssertEqual(delegate.alerts.count, 0)
        XCTAssertTrue(pumpManager.state.possibleBolusRecords.isEmpty)
    }

    func testPossibleRecordOfABolusWhoseAnswerWasLostReadAfterItsProgressIsNotToldOf() {
        startUnansweredBolus()
        let started = delegate.batches.first?.events.first?.dose
        let patchSentAt = pumpManager.state.pumpTime
        link.notify("2022100002005c090000000000")
        settle()
        XCTAssertEqual(pumpManager.state.bolusDose?.confirmation, .confirmed)
        link.notify("200200800600")
        settle()
        XCTAssertNil(pumpManager.state.bolusDose)

        link.notify("200001" + "3803f700")
        settle()
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 824, patchId: 247, start: patchSentAt.addingTimeInterval(5 * Self.minute), amount: 0.3, delivered: 0.3)
        )
        syncRecords()
        XCTAssertEqual(pumpManager.recordStore.records.first { $0.id == 824 }?.outcome, "unmatched")
        XCTAssertEqual(delegate.alerts.count, 0, "it could be its")
        XCTAssertEqual(pumpManager.state.possibleBolusRecords.map(\.sequence), [824])

        advanceClock(by: 60 * Self.minute)
        syncRecords()
        assertOneFinal(of: started)
        XCTAssertFalse(delegate.alerts.contains { $0.identifier.alertIdentifier.hasPrefix("com.nightscout.medtrumkit.bolus-not-counted") })
        XCTAssertTrue(pumpManager.state.possibleBolusRecords.isEmpty)
    }

    func testPossibleRecordKeptBeforeTheBolusWasConfirmedIsTakenForItsRecord() {
        startUnansweredBolus()
        let started = delegate.batches.first?.events.first?.dose
        let patchSentAt = pumpManager.state.pumpTime
        link.script(CommandType.CANCEL_BOLUS, fragments: "0714040000004800")
        guard case .success? = commandCancelBolus() else {
            XCTFail("Cancel failed")
            return
        }
        settle()

        link.notify("200001" + "3803f700")
        settle()
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 824, patchId: 247, start: patchSentAt.addingTimeInterval(5 * Self.minute), amount: 0.3, delivered: 0.1)
        )
        syncRecords()
        XCTAssertEqual(delegate.alerts.count, 0)
        XCTAssertEqual(pumpManager.state.possibleBolusRecords.map(\.sequence), [824])

        link.notify(Self.completion(delivered: 2, record: 824, patch: "f700"))
        settle()
        XCTAssertEqual(pumpManager.state.awaitingRecord.first?.confirmation, .confirmed)
        XCTAssertNil(pumpManager.state.awaitingRecord.first?.recordSequence)

        advanceClock(by: 60 * Self.minute)
        syncRecords()
        assertOneFinal(of: started)
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 0.1, accuracy: 0.001)
        XCTAssertEqual(delegate.alerts.count, 0)
        XCTAssertTrue(pumpManager.state.possibleBolusRecords.isEmpty)
    }

    private func cancelBolusAndFinalizeItFromOurEstimate(progress: String?) -> DoseEntry? {
        let state = activePatchState(patchId: 236, scheduledRate: 0.7, sequence: 489, reservoir: 119.9)
        state.basalDose = runningTempBasal(rate: 0.65, startedAgo: 10 * Self.minute, duration: 30 * Self.minute)
        state.basalState = .tempBasal
        makeManager(state)

        link.script(CommandType.SET_BOLUS, fragments: "0f1303000000ea01ec0059afa9174700")
        XCTAssertNil(commandBolus(1.0))
        let started = reports(of: .bolus).first
        if let progress {
            link.notify(progress)
        }
        link.script(CommandType.CANCEL_BOLUS, fragments: "0714040000004800")
        guard case .success? = commandCancelBolus() else {
            XCTFail("Cancel failed")
            return started
        }
        settle()

        link.notify("200001" + "ea01ec00")
        settle()
        let garbled = FakeMedtrumLink.Answer.garbled(
            PatchBytes.bolusRecord(sequence: 490, patchId: 236, start: Date.fromMedtrumSeconds(0x17A9_AF59), amount: 1, delivered: 0.5)
        )
        link.script(CommandType.GET_RECORD, garbled)
        link.script(CommandType.GET_RECORD, garbled)
        syncRecords()
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 490)
        advanceClock(by: 15 * Self.minute)
        syncRecords()

        assertOneFinal(of: started)
        XCTAssertEqual(delegate.alerts.count, 0)
        return started
    }

    private func readRecordOfTheCancelledBolusAgain(delivered: Double) {
        pumpManager.state.syncedSequenceNumber = 489
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 490, patchId: 236, start: Date.fromMedtrumSeconds(0x17A9_AF59), amount: 1, delivered: delivered)
        )
        syncRecords()
    }

    func sendBolus(
        _ units: Double,
        _ answer: FakeMedtrumLink.Answer,
        activationType: BolusActivationType = .manualNoRecommendation,
        answerTakes: TimeInterval = 0
    ) throws -> (atWrite: PumpManager.RawStateValue, error: PumpManagerError?) {
        let atWrite = Locked<PumpManager.RawStateValue?>(nil)
        link.script(CommandType.SET_BOLUS, answer) { [unowned self] in
            atWrite.value = delegate.savedState
            Thread.sleep(forTimeInterval: answerTakes)
        }

        let error = commandBolus(units, activationType: activationType)
        settle()

        XCTAssertNil(pumpManager.state.pendingBolus, "cleared as its outcome came in")
        XCTAssertNil(delegate.savedState?["pendingBolus"])
        return (try XCTUnwrap(atWrite.value, "nothing handed over before the write"), error)
    }

    func testRecordAnAnsweredBolusClaimedCouldBeNoUnansweredBolussOwn() throws {
        makeManager(unansweredBolusState())
        let patchSentAt = pumpManager.state.pumpTime

        link.script(
            CommandType.SET_BOLUS,
            PatchBytes.answer(
                command: CommandType.SET_BOLUS,
                body: UInt64(824).toData(length: 2) + UInt64(247).toData(length: 2) + patchSentAt.toMedtrumSeconds()
            )
        )
        XCTAssertNil(commandBolus(0.3))
        link.script(CommandType.CANCEL_BOLUS, fragments: "0714040000004800")
        guard case .success? = commandCancelBolus() else {
            XCTFail("Cancel failed")
            return
        }
        settle()
        let cancelled = try XCTUnwrap(delegate.batches.first?.events.first?.dose)
        XCTAssertEqual(pumpManager.state.currentSequenceNumber, 823)

        Thread.sleep(forTimeInterval: 1.05)
        link.script(CommandType.SET_BOLUS, .timeout)
        XCTAssertTrue(isUncertainDelivery(commandBolus(0.3)))
        settle()
        let unanswered = try XCTUnwrap(reports(of: .bolus).first { $0.syncIdentifier != cancelled.syncIdentifier })
        endUnansweredBolusAtItsDeadline()

        link.notify("200001" + "3803f700")
        settle()
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 824, patchId: 247, start: patchSentAt.addingTimeInterval(1), amount: 0.3, delivered: 0)
        )
        syncRecords()
        XCTAssertEqual(pumpManager.recordStore.records.first { $0.id == 824 }?.outcome?.hasPrefix("finalized bolus"), true)
        XCTAssertEqual(finals(of: cancelled).last?.deliveredUnits ?? -1, 0, accuracy: 0.001)

        advanceClock(by: 15 * Self.minute)
        syncRecords()

        assertOneFinal(of: unanswered)
        XCTAssertEqual(finals(of: unanswered).last?.deliveredUnits ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(delegate.alerts.count, 0)
    }

    func testRecordABolusSentLaterClaimedCouldBeNoUnansweredBolussOwn() throws {
        startUnansweredBolus()
        let unanswered = try XCTUnwrap(delegate.batches.first?.events.first?.dose)
        let patchSentAt = pumpManager.state.pumpTime
        endUnansweredBolusAtItsDeadline()

        Thread.sleep(forTimeInterval: 1.05)
        link.script(
            CommandType.SET_BOLUS,
            PatchBytes.answer(
                command: CommandType.SET_BOLUS,
                body: UInt64(824).toData(length: 2) + UInt64(247).toData(length: 2) + pumpManager.state.pumpTime
                    .toMedtrumSeconds()
            )
        )
        XCTAssertNil(commandBolus(0.3))
        link.script(CommandType.CANCEL_BOLUS, fragments: "0714040000004800")
        guard case .success? = commandCancelBolus() else {
            XCTFail("Cancel failed")
            return
        }
        settle()
        let cancelled = try XCTUnwrap(reports(of: .bolus).first { $0.syncIdentifier != unanswered.syncIdentifier })

        link.notify("200001" + "3803f700")
        settle()
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 824, patchId: 247, start: patchSentAt.addingTimeInterval(1), amount: 0.3, delivered: 0)
        )
        syncRecords()
        XCTAssertEqual(pumpManager.recordStore.records.first { $0.id == 824 }?.outcome?.hasPrefix("finalized bolus"), true)
        XCTAssertEqual(finals(of: cancelled).last?.deliveredUnits ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(finals(of: unanswered).count, 0)

        advanceClock(by: 15 * Self.minute)
        syncRecords()

        assertOneFinal(of: unanswered)
        XCTAssertEqual(finals(of: unanswered).last?.deliveredUnits ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(delegate.alerts.count, 0)
    }
}
