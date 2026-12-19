import LoopKit
@testable import MedtrumKit
import XCTest

extension ManagerTempBasalBackToBackScenarioTests {
    // MARK: - Reading after the command

    func testSuspendCommandAfterAChainReadsItsRecords() throws {
        runFirst()
        scriptReplacement(of: 1)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        link.script(CommandType.SUSPEND_PUMP, fragments: "071c050000001800")
        link.script(CommandType.GET_RECORD, recordOfFirst(delivered: 0.35))
        link.script(CommandType.GET_RECORD, PatchBytes.basalRecord(
            sequence: 132, patchId: Self.patchId, type: .STANDARD, start: Self.end1, end: Self.end1.addingTimeInterval(1), rate: 0.7, delivered: 0
        ))
        XCTAssertNil(commandSuspend())
        settle()

        let batch = try XCTUnwrap(delegate.batches.last?.events.compactMap(\.dose))
        XCTAssertEqual(batch.map(\.type), [.tempBasal, .tempBasal, .suspend])
        XCTAssertEqual(batch[0].deliveredUnits ?? 0, 0.35, accuracy: 0.001, "from its record")
        XCTAssertEqual(batch.map(\.isMutable), [false, false, false])
    }

    func testRecordsAreReadOnceTheBolusRightAfterIsOver() throws {
        runFirst(patchId: 236)
        pumpManager.openTempBasalEndReadDelay = 1
        scriptReplacement(of: 1, patchId: 236)
        link.script(CommandType.SET_BOLUS, fragments: "0f13280000007b00ec009786a8178900")

        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        XCTAssertNil(commandBolus(2.0))
        Thread.sleep(forTimeInterval: 1.5)
        settle()
        XCTAssertEqual(link.writtenCommands.last, CommandType.SET_BOLUS, "nothing read while it runs")

        link.script(CommandType.GET_RECORD, recordOfFirst(delivered: 0.35, patchId: 236))
        link.script(CommandType.GET_RECORD, PatchBytes.basalRecord(
            sequence: 132, patchId: 236, type: .STANDARD, start: Self.end1, end: Self.end1.addingTimeInterval(1), rate: 0.7, delivered: 0
        ))
        link.notify("202211802800040d7b00ec000000000000")
        settle()

        XCTAssertEqual(link.writtenCommands.last, CommandType.GET_RECORD)
        let final = try XCTUnwrap(finals(of: reports(of: .tempBasal).first { $0.unitsPerHour == 1.2 }).first)
        XCTAssertEqual(final.deliveredUnits ?? 0, 0.35, accuracy: 0.001)
        XCTAssertFalse(pumpManager.hasOpenTempBasalEnds)
    }

    func testBolusRecordAfterTheTempBasalsIsReadInTheSameRead() throws {
        runFirst()
        pumpManager.openTempBasalEndReadDelay = 1
        scriptReplacement(of: 1)
        let bolusStart = Self.end1.addingTimeInterval(2)
        link.script(CommandType.SET_BOLUS, bolusAnswer(record: 133, start: bolusStart))

        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        XCTAssertNil(commandBolus(0.5, activationType: .automatic))
        Thread.sleep(forTimeInterval: 1.5)
        settle()
        XCTAssertEqual(link.writtenCommands.last, CommandType.SET_BOLUS, "nothing read while it runs")

        link.script(CommandType.GET_RECORD, recordOfFirst(delivered: 0.35))
        link.script(CommandType.GET_RECORD, scheduledSecond(sequence: 132, at: Self.end1))
        link.script(CommandType.GET_RECORD, PatchBytes.bolusRecord(
            sequence: 133, patchId: Self.patchId, start: bolusStart, amount: 0.5, delivered: 0.45
        ))
        link.notify(completion(delivered: 0.5, record: 133))
        settle()

        XCTAssertEqual(link.writtenCommands.suffix(4), [
            CommandType.SET_BOLUS, CommandType.GET_RECORD, CommandType.GET_RECORD, CommandType.GET_RECORD
        ])
        XCTAssertTrue(link.writes.suffix(3).allSatisfy { $0.timeout <= MedtrumPumpManager.tempBasalEndRecordTimeout })
        let tempBasalFinal = try XCTUnwrap(finals(of: reports(of: .tempBasal).first { $0.unitsPerHour == 1.2 }).first)
        XCTAssertEqual(tempBasalFinal.deliveredUnits ?? 0, 0.35, accuracy: 0.001)
        let bolusFinal = try XCTUnwrap(finals(of: reports(of: .bolus).first).first)
        XCTAssertEqual(bolusFinal.deliveredUnits ?? 0, 0.45, accuracy: 0.001, "from its record")
        XCTAssertLessThanOrEqual(batchIndex(ofFinal: tempBasalFinal) ?? .max, batchIndex(ofFinal: bolusFinal) ?? -1)
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 133)
        XCTAssertFalse(pumpManager.hasOpenTempBasalEnds)
    }

    func testHaltWithTheBolussCompletionReadsTheTempBasalsItEndedBeforeTheBolusGoesOut() throws {
        let (bolus, second) = try startBolusRightAfterTheSet()

        link.script(CommandType.GET_RECORD, recordOfFirst(delivered: 0.35))
        link.script(CommandType.GET_RECORD, scheduledSecond(sequence: 132, at: Self.end1))
        link.script(CommandType.GET_RECORD, PatchBytes.bolusRecord(
            sequence: 133, patchId: Self.patchId, start: Self.end1.addingTimeInterval(2), amount: 0.5, delivered: 0.3
        ))
        link.script(CommandType.GET_RECORD, PatchBytes.basalRecord(
            sequence: 134, patchId: Self.patchId, type: .ABSOLUTE_TEMP, start: Self.end1.addingTimeInterval(1),
            end: Self.end1.addingTimeInterval(4), rate: 0.5, delivered: 0.05, endReason: .STOP_EMPTY
        ))
        link.notify(emptyWithCompletion(delivered: 0.3, newestRecord: 135))
        settle()

        XCTAssertEqual(link.writtenCommands.suffix(5), [
            CommandType.SET_BOLUS, CommandType.GET_RECORD, CommandType.GET_RECORD, CommandType.GET_RECORD, CommandType.GET_RECORD
        ])
        let firstFinal = try XCTUnwrap(finals(of: reports(of: .tempBasal).first { $0.unitsPerHour == 1.2 }).first)
        XCTAssertEqual(firstFinal.deliveredUnits ?? 0, 0.35, accuracy: 0.001, "from its record")
        let secondFinal = try XCTUnwrap(finals(of: second).first)
        XCTAssertEqual(secondFinal.deliveredUnits ?? 0, 0.05, accuracy: 0.001, "from its record")
        assertOneFinal(of: second)

        let index = try XCTUnwrap(batchIndex(ofFinal: firstFinal))
        XCTAssertEqual(batchIndex(ofFinal: secondFinal), index)
        let batch = delegate.batches[index].events.compactMap(\.dose)
        XCTAssertEqual(batch.map(\.type), [.tempBasal, .tempBasal, .suspend, .bolus])
        XCTAssertEqual(batch.map(\.isMutable), [false, false, false, true])
        XCTAssertEqual(batch[3].deliveredUnits ?? 0, 0.3, accuracy: 0.001)
        XCTAssertFalse(
            delegate.batches[..<index].contains { $0.events.contains { $0.dose?.type == .suspend } },
            "nothing ahead of the finals"
        )

        let bolusFinal = try XCTUnwrap(finals(of: bolus).first)
        XCTAssertEqual(bolusFinal.deliveredUnits ?? 0, 0.3, accuracy: 0.001, "from its record")
        XCTAssertGreaterThan(batchIndex(ofFinal: bolusFinal) ?? -1, index)
        XCTAssertFalse(pumpManager.hasOpenTempBasalEnds)
        XCTAssertNil(pumpManager.pendingTempBasalEnd)
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 134)
    }

    func testHaltWithTheBolussCompletionWhoseReadFailsGoesFinalFromOurEstimate() throws {
        let (_, second) = try startBolusRightAfterTheSet()

        link.script(CommandType.GET_RECORD, .timeout)
        link.notify(emptyWithCompletion(delivered: 0.3, newestRecord: 135))
        settle()

        XCTAssertEqual(link.writtenCommands.last, CommandType.GET_RECORD)
        let firstFinal = try XCTUnwrap(finals(of: reports(of: .tempBasal).first { $0.unitsPerHour == 1.2 }).first)
        XCTAssertEqual(firstFinal.deliveredUnits ?? 0, 0.4, accuracy: 0.001, "by our estimate")
        let secondFinal = try XCTUnwrap(finals(of: second).first)
        XCTAssertEqual(secondFinal.deliveredUnits ?? -1, 0, accuracy: 0.001, "by our estimate: seconds at 0.5 U/h")
        let index = try XCTUnwrap(batchIndex(ofFinal: firstFinal))
        let batch = delegate.batches[index].events.compactMap(\.dose)
        XCTAssertEqual(batch.map(\.type), [.tempBasal, .tempBasal, .suspend, .bolus])
        XCTAssertEqual(batch.map(\.isMutable), [false, false, false, true])
        XCTAssertNil(pumpManager.pendingTempBasalEnd)
    }

    func testHaltWithTheBolussCompletionReadsTheTempBasalsItEndedOnASlowLink() throws {
        let (_, second) = try startBolusRightAfterTheSet()

        let slow = { [unowned self] in self.advanceClock(by: 7) }
        link.script(CommandType.GET_RECORD, .fragments(recordOfFirst(delivered: 0.35)), then: slow)
        link.script(CommandType.GET_RECORD, .fragments(scheduledSecond(sequence: 132, at: Self.end1)), then: slow)
        link.script(CommandType.GET_RECORD, .fragments(PatchBytes.bolusRecord(
            sequence: 133, patchId: Self.patchId, start: Self.end1.addingTimeInterval(2), amount: 0.5, delivered: 0.3
        )), then: slow)
        link.script(CommandType.GET_RECORD, .fragments(secondsRecordEmptied()), then: slow)
        link.notify(emptyWithCompletion(delivered: 0.3, newestRecord: 135))
        settle()

        let firstFinal = try XCTUnwrap(finals(of: reports(of: .tempBasal).first { $0.unitsPerHour == 1.2 }).first)
        XCTAssertEqual(firstFinal.deliveredUnits ?? 0, 0.35, accuracy: 0.001, "from its record")
        let secondFinal = try XCTUnwrap(finals(of: second).first)
        XCTAssertEqual(secondFinal.deliveredUnits ?? 0, 0.05, accuracy: 0.001, "from its record")
        XCTAssertTrue(
            link.writes.suffix(4).allSatisfy { $0.timeout > MedtrumPumpManager.tempBasalEndRecordTimeout - 1 },
            "each given the time a record may take"
        )
    }

    func testHaltWithTheBolusStillRunningReadsTheTempBasalsOnceItCompletes() throws {
        let (bolus, second) = try startBolusRightAfterTheSet()

        link.notify(halt(.reservoirEmpty, at: nil, newestRecord: 135))
        settle()
        XCTAssertEqual(link.writtenCommands.last, CommandType.SET_BOLUS, "nothing read while it runs")
        XCTAssertTrue(finals(of: second).isEmpty, "not from our estimate")
        XCTAssertNotNil(pumpManager.pendingTempBasalEnd)
        XCTAssertFalse(delegate.batches.contains { $0.events.contains { $0.dose?.type == .suspend } })

        link.script(CommandType.GET_RECORD, recordOfFirst(delivered: 0.35))
        link.script(CommandType.GET_RECORD, scheduledSecond(sequence: 132, at: Self.end1))
        link.script(CommandType.GET_RECORD, PatchBytes.bolusRecord(
            sequence: 133, patchId: Self.patchId, start: Self.end1.addingTimeInterval(2), amount: 0.5, delivered: 0.3
        ))
        link.script(CommandType.GET_RECORD, secondsRecordEmptied())
        link.notify(emptyWithCompletion(delivered: 0.3, newestRecord: 135))
        settle()

        let firstFinal = try XCTUnwrap(finals(of: reports(of: .tempBasal).first { $0.unitsPerHour == 1.2 }).first)
        XCTAssertEqual(firstFinal.deliveredUnits ?? 0, 0.35, accuracy: 0.001, "from its record")
        let secondFinal = try XCTUnwrap(finals(of: second).first)
        XCTAssertEqual(secondFinal.deliveredUnits ?? 0, 0.05, accuracy: 0.001, "from its record")
        let index = try XCTUnwrap(batchIndex(ofFinal: firstFinal))
        let batch = delegate.batches[index].events.compactMap(\.dose)
        XCTAssertEqual(batch.map(\.type), [.tempBasal, .tempBasal, .suspend, .bolus])
        XCTAssertEqual(batch.map(\.isMutable), [false, false, false, true])
        let bolusFinal = try XCTUnwrap(finals(of: bolus).first)
        XCTAssertEqual(bolusFinal.deliveredUnits ?? 0, 0.3, accuracy: 0.001, "from its record")
        XCTAssertNil(pumpManager.pendingTempBasalEnd)
    }

    func testHaltWithTheBolusStillRunningGoesFinalFromOurEstimateOnceTheWaitIsUp() throws {
        let wait = MedtrumPumpManager.tempBasalEndBolusWait
        MedtrumPumpManager.tempBasalEndBolusWait = 0.5
        defer { MedtrumPumpManager.tempBasalEndBolusWait = wait }
        let (_, second) = try startBolusRightAfterTheSet()

        link.notify(halt(.reservoirEmpty, at: nil, newestRecord: 135))
        settle()
        XCTAssertTrue(finals(of: second).isEmpty)

        Thread.sleep(forTimeInterval: 1)
        settle()

        XCTAssertEqual(link.writtenCommands.last, CommandType.SET_BOLUS, "nothing read")
        let firstFinal = try XCTUnwrap(finals(of: reports(of: .tempBasal).first { $0.unitsPerHour == 1.2 }).first)
        XCTAssertEqual(firstFinal.deliveredUnits ?? 0, 0.4, accuracy: 0.001, "by our estimate")
        XCTAssertEqual(finals(of: second).first?.deliveredUnits ?? -1, 0, accuracy: 0.001, "by our estimate")
        let index = try XCTUnwrap(batchIndex(ofFinal: firstFinal))
        XCTAssertEqual(delegate.batches[index].events.compactMap(\.dose).map(\.type).prefix(3), [.tempBasal, .tempBasal, .suspend])
        XCTAssertNil(pumpManager.pendingTempBasalEnd)
    }

    func testHaltDuringTheReadOfTheCancelsRecordIsReportedBehindItsFinal() throws {
        runFirst()
        link.script(CommandType.CANCEL_TEMP_BASAL, cancelAnswer(record: 131, at: Self.end1))
        link.script(
            CommandType.GET_RECORD,
            .fragments(recordOfFirst(delivered: 0.35)),
            thenNotify: [halt(.reservoirEmpty, at: nil, newestRecord: 132)]
        )
        XCTAssertNil(commandTempBasal(0, duration: 0))
        settle()

        let final = try XCTUnwrap(finals(of: reports(of: .tempBasal).first { $0.unitsPerHour == 1.2 }).first)
        XCTAssertEqual(final.deliveredUnits ?? 0, 0.35, accuracy: 0.001, "from its record")
        let index = try XCTUnwrap(batchIndex(ofFinal: final))
        XCTAssertEqual(delegate.batches[index].events.compactMap(\.dose).map(\.type), [.tempBasal, .basal, .suspend])
        XCTAssertFalse(delegate.batches[..<index].contains { $0.events.contains { $0.dose?.type == .suspend } })
        XCTAssertEqual(pumpManager.state.basalDose.type, .suspend)
    }

    func testTempBasalsRecordReadAsItEndsAtTheBolussAnsweredNumberLeavesTheBolusItsNext() throws {
        let (bolus, second) = try startBolusRightAfterTheSet()

        link.script(CommandType.GET_RECORD, recordOfFirst(delivered: 0.35))
        link.script(CommandType.GET_RECORD, scheduledSecond(sequence: 132, at: Self.end1))
        link.script(CommandType.GET_RECORD, secondsRecordEmptied(sequence: 133))
        link.notify(emptyWithCompletion(delivered: 0.3, newestRecord: 134))
        settle()
        XCTAssertEqual(finals(of: second).first?.deliveredUnits ?? -1, 0.05, accuracy: 0.001, "from its record")
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 133)
        XCTAssertTrue(finals(of: bolus).isEmpty)

        link.script(CommandType.GET_RECORD, PatchBytes.bolusRecord(
            sequence: 134, patchId: Self.patchId, start: Self.end1.addingTimeInterval(2), amount: 0.5, delivered: 0.3
        ))
        syncRecords()

        XCTAssertEqual(pumpManager.recordStore.records.first { $0.id == 134 }?.outcome?.hasPrefix("finalized bolus"), true)
        let bolusFinal = try XCTUnwrap(finals(of: bolus).first)
        XCTAssertEqual(bolusFinal.deliveredUnits ?? 0, 0.3, accuracy: 0.001, "from its record")
    }

    func testBolusCancelledWhileTheReadWaitsGoesOutWithWhatItsCompletionRaisedIt() throws {
        let (bolus, _) = try startBolusRightAfterTheSet()
        link.notify("200200" + "000400")
        link.notify(halt(.reservoirEmpty, at: nil, newestRecord: 135))
        settle()

        link.script(CommandType.CANCEL_BOLUS, fragments: "0714040000004800")
        link.script(
            CommandType.GET_RECORD,
            .fragments(recordOfFirst(delivered: 0.35)),
            thenNotify: [emptyWithCompletion(delivered: 0.25, newestRecord: 135)]
        )
        link.script(CommandType.GET_RECORD, scheduledSecond(sequence: 132, at: Self.end1))
        link.script(CommandType.GET_RECORD, PatchBytes.bolusRecord(
            sequence: 133, patchId: Self.patchId, start: Self.end1.addingTimeInterval(2), amount: 0.5, delivered: 0.25
        ))
        link.script(CommandType.GET_RECORD, secondsRecordEmptied())
        guard case .success? = commandCancelBolus() else {
            XCTFail("Cancel failed")
            return
        }
        settle()

        let firstFinal = try XCTUnwrap(finals(of: reports(of: .tempBasal).first { $0.unitsPerHour == 1.2 }).first)
        let index = try XCTUnwrap(batchIndex(ofFinal: firstFinal))
        let batch = delegate.batches[index].events.compactMap(\.dose)
        XCTAssertEqual(batch.map(\.type), [.tempBasal, .tempBasal, .suspend, .bolus])
        XCTAssertEqual(batch[3].isMutable, true)
        XCTAssertEqual(batch[3].deliveredUnits ?? 0, 0.25, accuracy: 0.001, "as its completion raised it")
        XCTAssertEqual(finals(of: bolus).first?.deliveredUnits ?? 0, 0.25, accuracy: 0.001, "from its record")
    }

    func testHaltWithTheBolussCompletionReadOnASlowLinkStopsForTheLoopWaitingOnIt() throws {
        let (_, second) = try startBolusRightAfterTheSet()

        link.script(CommandType.GET_TIME, PatchBytes.answer(command: CommandType.GET_TIME, body: Date.now.toMedtrumSeconds()))
        let fetched = expectation(description: "GetTime")
        let slow = { [unowned self] in self.advanceClock(by: 7) }
        link.script(CommandType.GET_RECORD, .fragments(recordOfFirst(delivered: 0.35)), then: slow)
        link.script(CommandType.GET_RECORD, .fragments(scheduledSecond(sequence: 132, at: Self.end1))) { [unowned self] in
            slow()
            pumpManager.state.pumpTimeSyncedAt = .distantPast
            DispatchQueue.global().async {
                StateSyncer.fetchPatchTimeIfStale(pumpManager: self.pumpManager)
                fetched.fulfill()
            }
            let deadline = Date.now.addingTimeInterval(1)
            while pumpManager.readsLongerAsTempBasalEnds, Date.now < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        link.script(CommandType.GET_RECORD, .fragments(PatchBytes.bolusRecord(
            sequence: 133, patchId: Self.patchId, start: Self.end1.addingTimeInterval(2), amount: 0.5, delivered: 0.3
        )), then: slow)
        link.notify(emptyWithCompletion(delivered: 0.3, newestRecord: 135))
        wait(for: [fetched], timeout: 5)
        settle()

        XCTAssertEqual(link.writtenCommands.suffix(4), [
            CommandType.GET_RECORD, CommandType.GET_RECORD, CommandType.GET_RECORD, CommandType.GET_TIME
        ])
        let firstFinal = try XCTUnwrap(finals(of: reports(of: .tempBasal).first { $0.unitsPerHour == 1.2 }).first)
        XCTAssertEqual(firstFinal.deliveredUnits ?? 0, 0.35, accuracy: 0.001, "from its record")
        XCTAssertEqual(finals(of: second).first?.deliveredUnits ?? -1, 0, accuracy: 0.001, "by our estimate: its record unread")
    }

    func testHaltWithTheBolussCompletionReadOnASlowLinkStopsForADeactivation() throws {
        let (_, second) = try startBolusRightAfterTheSet()

        let deactivated = expectation(description: "deactivatePatch")
        let result = Locked<MedtrumDeactivatePatchResult?>(nil)
        let slow = { [unowned self] in self.advanceClock(by: 7) }
        link.script(CommandType.GET_RECORD, .fragments(recordOfFirst(delivered: 0.35)), then: slow)
        link.script(CommandType.GET_RECORD, .fragments(scheduledSecond(sequence: 132, at: Self.end1))) { [unowned self] in
            slow()
            DispatchQueue.global().async {
                self.pumpManager.deactivatePatch { outcome in
                    result.value = outcome
                    deactivated.fulfill()
                }
            }
            let deadline = Date.now.addingTimeInterval(1)
            while pumpManager.readsLongerAsTempBasalEnds, Date.now < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        link.script(CommandType.GET_RECORD, .fragments(PatchBytes.bolusRecord(
            sequence: 133, patchId: Self.patchId, start: Self.end1.addingTimeInterval(2), amount: 0.5, delivered: 0.3
        )), then: slow)
        link.script(CommandType.GET_RECORD, secondsRecordEmptied())
        link.script(CommandType.GET_RECORD, PatchBytes.otherRecord(type: 10, sequence: 135, patchId: Self.patchId))
        link.script(
            CommandType.STOP_PATCH,
            PatchBytes.answer(command: CommandType.STOP_PATCH, body: UInt64(10).toData(length: 2) + Self.patchId.toData(length: 2))
        )
        link.notify(emptyWithCompletion(delivered: 0.3, newestRecord: 135))
        wait(for: [deactivated], timeout: 5)
        settle()

        guard case .success? = result.value else {
            XCTFail("Not deactivated: \(String(describing: result.value))")
            return
        }
        XCTAssertEqual(link.writtenCommands.suffix(6), [
            CommandType.GET_RECORD, CommandType.GET_RECORD, CommandType.GET_RECORD,
            CommandType.GET_RECORD, CommandType.GET_RECORD, CommandType.STOP_PATCH
        ])
        let firstFinal = try XCTUnwrap(finals(of: reports(of: .tempBasal).first { $0.unitsPerHour == 1.2 }).first)
        XCTAssertEqual(firstFinal.deliveredUnits ?? 0, 0.35, accuracy: 0.001, "from its record")
        XCTAssertEqual(finals(of: second).first?.deliveredUnits ?? -1, 0, accuracy: 0.001, "by our estimate: the read stopped short of it")
    }

    func testWaitForTheLinkNeverOverNoLongerCountsOnceItExpires() {
        let expiry = MedtrumPumpManager.loopWaitExpiry
        MedtrumPumpManager.loopWaitExpiry = 0.3
        defer { MedtrumPumpManager.loopWaitExpiry = expiry }
        runFirst()
        MedtrumLogger.pumpManager = pumpManager
        defer { MedtrumLogger.pumpManager = nil }
        pumpManager.state.basalDose = UnfinalizedDose(suspendStartTime: Date.now)
        XCTAssertTrue(pumpManager.readsLongerAsTempBasalEnds)

        _ = pumpManager.loopBeginsWaiting()
        XCTAssertFalse(pumpManager.readsLongerAsTempBasalEnds, "waiting")
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertTrue(pumpManager.readsLongerAsTempBasalEnds, "expired")
        settle()
        XCTAssertEqual(delegate.logEntries.filter { $0.message.contains("no longer counted") }.count, 1)
    }

    private func secondsRecordEmptied(sequence: Int = 134) -> [String] {
        PatchBytes.basalRecord(
            sequence: sequence, patchId: Self.patchId, type: .ABSOLUTE_TEMP, start: Self.end1.addingTimeInterval(1),
            end: Self.end1.addingTimeInterval(4), rate: 0.5, delivered: 0.05, endReason: .STOP_EMPTY
        )
    }

    private func startBolusRightAfterTheSet() throws -> (bolus: DoseEntry, second: DoseEntry) {
        runFirst()
        pumpManager.openTempBasalEndReadDelay = 1
        scriptReplacement(of: 1)
        link.script(CommandType.SET_BOLUS, bolusAnswer(record: 133, start: Self.end1.addingTimeInterval(2)))

        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        XCTAssertNil(commandBolus(0.5, activationType: .automatic))
        Thread.sleep(forTimeInterval: 1.5)
        settle()
        XCTAssertEqual(link.writtenCommands.last, CommandType.SET_BOLUS, "nothing read while it runs")
        XCTAssertTrue(pumpManager.hasOpenTempBasalEnds)

        let bolus = try XCTUnwrap(reports(of: .bolus).first)
        let second = try XCTUnwrap(reports(of: .tempBasal).first { $0.unitsPerHour == 0.5 })
        return (bolus, second)
    }

    private func emptyWithCompletion(delivered: Double, newestRecord: Int) -> String {
        let storage = UInt64(newestRecord).toData(length: 2) + Self.patchId.toData(length: 2)
        let bolus = Data([0x80]) + UInt64((delivered / 0.05).rounded()).toData(length: 2)
        return (Data([PatchState.reservoirEmpty.rawValue, 0x02, 0x01]) + bolus + storage).hexEncodedString()
    }

    func testOverdueTempBasalEndedBackToBackGoesFinalWithAStatusBatch() throws {
        runFirst()
        scriptReplacement(of: 1)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        advanceClock(by: MedtrumPumpManager.openTempBasalEndMaximumWait + Self.minute)
        link.deliverFullStatus(notification: running(rate: 0.5, from: Self.end1.addingTimeInterval(1), sequence: 132), duringReconnect: false)
        settle()

        let batch = try XCTUnwrap(delegate.batches.last?.events.compactMap(\.dose))
        let old = try XCTUnwrap(batch.first { $0.unitsPerHour == 1.2 })
        XCTAssertEqual(old.isMutable, false)
        XCTAssertEqual(old.deliveredUnits ?? 0, 0.4, accuracy: 0.001, "by our estimate")
        XCTAssertFalse(pumpManager.hasOpenTempBasalEnds)
    }

    func testScheduleShownWhileAnUnansweredCancelWasInFlightIsTakenOnceItFailed() throws {
        let first = runFirst()
        link.script(CommandType.CANCEL_TEMP_BASAL, .timeout) { [unowned self] in
            link.notify(PatchBytes.basalNotification(type: .STANDARD, sequence: 131, patchId: Self.patchId, start: Self.end1, rate: 0.7))
        }
        link.script(CommandType.GET_RECORD, recordOfFirst(delivered: 0.35))
        XCTAssertTrue(isUncertainDelivery(commandTempBasal(0.5, duration: 30 * Self.minute)))
        settle()

        XCTAssertEqual(pumpManager.state.basalDose.type, .basal)
        let final = try XCTUnwrap(finals(of: reports(of: .tempBasal).first { $0.startDate == first.startDate }).first)
        XCTAssertEqual(final.deliveredUnits ?? 0, 0.35, accuracy: 0.001)
        XCTAssertEqual(reports(of: .basal).count, 1)
    }

    func testEstimateOfATempBasalEndedBackToBackCountsItsRateUpToTheCancel() throws {
        runFirst(rate: 30)
        link.script(CommandType.CANCEL_TEMP_BASAL, cancelAnswer(record: 131, at: Self.end1.addingTimeInterval(-4)))
        link.script(CommandType.SET_TEMP_BASAL, setAnswer(rate: 0.5, record: 132, at: Self.end1.addingTimeInterval(-3)))
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        advanceClock(by: MedtrumPumpManager.openTempBasalEndMaximumWait + Self.minute)
        link.script(CommandType.GET_RECORD, .timeout)
        syncRecords()

        let open = try XCTUnwrap(reports(of: .tempBasal).first { $0.unitsPerHour == 30 })
        let final = try XCTUnwrap(finals(of: open).first)
        XCTAssertEqual(final.deliveredUnits ?? 0, 9.95, accuracy: 0.001, "30 U/h × (20 min - 4 s), not 10 U")
        XCTAssertEqual(final.endDate, open.endDate)
    }

    func testEstimateOfATempBasalEndedBackToBackGoesFromItsLastStatus() throws {
        let first = runFirst()
        let status = NotificationPacket()
        status.totalData = FakeMedtrumLink.bytes(PatchBytes.basalNotification(
            type: .ABSOLUTE_TEMP, sequence: 130, patchId: Self.patchId, start: Self.start1, rate: 1.2, delivered: 0.1
        ))
        var response = status.parseResponse()
        response.receivedAt = response.receivedAt.addingTimeInterval(-10 * Self.minute)
        response.receivedUptime += uptimeOffset.value - 10 * Self.minute
        link.onQueue { self.pumpManager.handleStatus(response, duringReconnect: false, fullSync: false) }
        settle()
        XCTAssertEqual(first.snapshot.statusDelivery ?? 0, 0.1, accuracy: 0.001)

        scriptReplacement(of: 1)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()
        advanceClock(by: MedtrumPumpManager.openTempBasalEndMaximumWait + Self.minute)
        link.script(CommandType.GET_RECORD, .timeout)
        syncRecords()

        let final = try XCTUnwrap(finals(of: reports(of: .tempBasal).first { $0.unitsPerHour == 1.2 }).first)
        XCTAssertEqual(final.deliveredUnits ?? 0, 0.3, accuracy: 0.001)
    }

    // MARK: - Held, and too many to read

    func testHaltWhileTheSetAwaitsItsAnswerHoldsTheNewOneBehindTheOldOnesFinal() throws {
        runFirst()
        link.script(CommandType.CANCEL_TEMP_BASAL, cancelAnswer(record: 131, at: Self.end1))
        link.script(CommandType.SET_TEMP_BASAL, .fragments(setAnswer(rate: 0.5, record: 132, at: Self.end1.addingTimeInterval(1))), thenNotify: [
            halt(.suspended, at: Self.end1, newestRecord: 131)
        ])
        link.script(CommandType.GET_RECORD, recordOfFirst(delivered: 0.35))
        link.script(CommandType.SYNCHRONIZE, haltedStatus())
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        let batch = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose))
        XCTAssertEqual(batch.map(\.type), [.tempBasal, .suspend, .tempBasal])
        XCTAssertEqual(batch[0].isMutable, false)
        XCTAssertEqual(batch[0].deliveredUnits ?? 0, 0.35, accuracy: 0.001)
        XCTAssertEqual(batch[0].endDate, batch[1].startDate)

        XCTAssertEqual(link.writtenCommands.last, CommandType.SYNCHRONIZE, "asked for right after the command")
        XCTAssertEqual(link.writtenCommands.filter { $0 == CommandType.SYNCHRONIZE }.count, 1, "once")
        let ended = try XCTUnwrap(finals(of: reports(of: .tempBasal).first { $0.unitsPerHour == 0.5 }).first)
        XCTAssertTrue(reports(of: .suspend).contains { $0.startDate == ended.endDate }, "the suspend from where it ended")
        XCTAssertEqual(pumpManager.state.basalDose.type, .suspend)
    }

    func testNoStatusIsAskedForAfterASetWithNoHalt() throws {
        runFirst()
        scriptReplacement(of: 1)
        link.script(CommandType.GET_RECORD, recordOfFirst(delivered: 0.35))
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        XCTAssertFalse(link.writtenCommands.contains(CommandType.SYNCHRONIZE))
        XCTAssertEqual(pumpManager.state.basalDose.type, .tempBasal)
    }

    private func haltedStatus() -> FakeMedtrumLink.Answer {
        .fragments(PatchBytes.answer(command: CommandType.SYNCHRONIZE, body: Data(hex: halt(.suspended, at: nil, newestRecord: 131))!))
    }

    func testCancelAfterAChainWithTooManyRecordsToReadFinalizesItFromOurEstimate() throws {
        runFirst()
        scriptReplacement(of: 1)
        link.script(CommandType.GET_RECORD, .timeout)
        XCTAssertNil(commandTempBasal(0.5, duration: 30 * Self.minute))
        settle()

        let last = 131 + MedtrumPumpManager.tempBasalEndMaxRecords
        link.script(CommandType.CANCEL_TEMP_BASAL, cancelAnswer(record: last, at: Self.end2))
        XCTAssertNil(commandTempBasal(0, duration: 0))
        settle()

        XCTAssertEqual(link.writtenCommands.last, CommandType.CANCEL_TEMP_BASAL, "nothing read")
        let batch = try XCTUnwrap(delegate.batches.last?.events.compactMap(\.dose))
        XCTAssertEqual(batch.map(\.type), [.tempBasal, .tempBasal, .basal])
        XCTAssertEqual(batch.map(\.isMutable), [false, false, false])
        XCTAssertEqual(batch[0].deliveredUnits ?? 0, 0.4, accuracy: 0.001)
    }

    // MARK: - Ends dated from the patch start, not the skew

    private static let stoppedAt = start1.addingTimeInterval(600)

    private func recordStoppedAt(endReason: BasalEndReason = .SUCCESS) -> [String] {
        PatchBytes.basalRecord(
            sequence: 131, patchId: Self.patchId, type: .ABSOLUTE_TEMP, start: Self.start1, end: Self.stoppedAt, rate: 1.2,
            delivered: 0.2, endReason: endReason
        )
    }

    func testTempBasalTheScheduleEndedEndsWhereThePatchStoppedItWithThePatchClockAnHourAhead() throws {
        try assertScheduleEndsItWhereThePatchStoppedIt(patchAhead: 3600)
    }

    func testTempBasalTheScheduleEndedEndsWhereThePatchStoppedItWithThePatchClockAnHourBehind() throws {
        try assertScheduleEndsItWhereThePatchStoppedIt(patchAhead: -3600)
    }

    private func assertScheduleEndsItWhereThePatchStoppedIt(patchAhead: TimeInterval, line: UInt = #line) throws {
        let first = runFirst(patchAhead: patchAhead)
        link.script(CommandType.GET_RECORD, recordStoppedAt())
        link.notify(PatchBytes.basalNotification(type: .STANDARD, sequence: 131, patchId: Self.patchId, start: Self.stoppedAt, rate: 0.7))
        settle()

        let batch = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose), line: line)
        XCTAssertEqual(batch.map(\.type), [.tempBasal, .basal], line: line)
        XCTAssertEqual(batch[0].endDate.timeIntervalSince(first.startDate), 600, accuracy: 0.001, line: line)
        XCTAssertEqual(batch[0].endDate, batch[1].startDate, line: line)
        XCTAssertEqual(batch[0].deliveredUnits ?? 0, 0.2, accuracy: 0.001, line: line)
    }

    func testTempBasalTheSuspendEndedEndsWhereThePatchSuspendedWithThePatchClockAnHourAhead() throws {
        try assertSuspendEndsItWhereThePatchSuspended(patchAhead: 3600)
    }

    func testTempBasalTheSuspendEndedEndsWhereThePatchSuspendedWithThePatchClockAnHourBehind() throws {
        try assertSuspendEndsItWhereThePatchSuspended(patchAhead: -3600)
    }

    private func assertSuspendEndsItWhereThePatchSuspended(patchAhead: TimeInterval, line: UInt = #line) throws {
        let first = runFirst(patchAhead: patchAhead)
        link.script(CommandType.GET_RECORD, recordStoppedAt())
        link.notify(halt(.suspended, at: Self.stoppedAt, newestRecord: 131))
        settle()

        let batch = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose), line: line)
        XCTAssertEqual(batch.map(\.type), [.tempBasal, .suspend], line: line)
        XCTAssertEqual(batch[0].endDate.timeIntervalSince(first.startDate), 600, accuracy: 0.001, line: line)
        XCTAssertEqual(batch[0].endDate, batch[1].startDate, line: line)
        XCTAssertEqual(batch[0].deliveredUnits ?? 0, 0.2, accuracy: 0.001, line: line)
    }

    func testTempBasalAResumeEndedEndsWhereTheResumeStartedWithThePatchClockAnHourAhead() throws {
        try assertResumeEndsItWhereTheResumeStarted(patchAhead: 3600)
    }

    func testTempBasalAResumeEndedEndsWhereTheResumeStartedWithThePatchClockAnHourBehind() throws {
        try assertResumeEndsItWhereTheResumeStarted(patchAhead: -3600)
    }

    private func assertResumeEndsItWhereTheResumeStarted(patchAhead: TimeInterval, line: UInt = #line) throws {
        let first = runFirst(patchAhead: patchAhead)
        link.script(CommandType.RESUME_PUMP, PatchBytes.segmentAnswer(
            command: CommandType.RESUME_PUMP, type: .STANDARD, rate: 0.7, sequence: 131, patchId: Self.patchId, start: Self.stoppedAt
        ))
        link.script(CommandType.GET_RECORD, PatchBytes.basalRecord(
            sequence: 131, patchId: Self.patchId, type: .ABSOLUTE_TEMP, start: Self.start1, end: Self.stoppedAt, rate: 1.2,
            delivered: 0.15, endReason: .SUSPEND_MANUAL
        ))
        XCTAssertNil(commandResume(), line: line)
        settle()

        let batch = try XCTUnwrap(delegate.batches.first?.events.compactMap(\.dose), line: line)
        XCTAssertEqual(batch.map(\.type), [.tempBasal, .basal], "the schedule after it: no suspend was reported", line: line)
        XCTAssertEqual(batch[0].endDate.timeIntervalSince(first.startDate), 600, accuracy: 0.001, line: line)
        XCTAssertEqual(batch[0].endDate, batch[1].startDate, line: line)
        XCTAssertEqual(batch[0].deliveredUnits ?? 0, 0.15, accuracy: 0.001, "from its record", line: line)
    }
}
