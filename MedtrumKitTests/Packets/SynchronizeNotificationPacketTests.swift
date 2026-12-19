@testable import MedtrumKit
import XCTest

final class NotificationPacketTests: XCTestCase {
    func testBasalDataProvided() throws {
        let response = Data([32, 40, 64, 6, 25, 0, 14, 0, 84, 163, 173, 17, 17, 64, 0, 152, 14, 0, 16])
        let packet = NotificationPacket()

        packet.totalData = response

        let actual = packet.parseResponse()
        XCTAssertEqual(actual.state, .active)
        XCTAssertEqual(actual.basal?.type, .ABSOLUTE_TEMP)
        XCTAssertEqual(actual.basal?.rate ?? 0, 0.85, accuracy: 0.01)
        XCTAssertEqual(actual.basal?.sequence, 25)
        XCTAssertEqual(actual.basal?.startTime, Date(timeIntervalSince1970: 1_685_126_612))
        XCTAssertEqual(actual.reservoir ?? 0, 186.80, accuracy: 0.01)
    }

    func testSequenceDataProvided() throws {
        let response = Data([32, 0, 17, 167, 0, 14, 0, 0, 0, 0, 0, 0])
        let packet = NotificationPacket()

        packet.totalData = response

        let actual = packet.parseResponse()
        XCTAssertEqual(actual.state, .active)
        XCTAssertEqual(actual.storage?.sequence, 167)
    }

    func testTruncatedPayloadKeepsOnlyTheState() throws {
        let packet = NotificationPacket()
        packet.totalData = Data([98, 0x20, 0x03, 20, 0, 167, 0])

        let actual = packet.parseResponse()
        XCTAssertEqual(actual.state, .reservoirEmpty)
        XCTAssertTrue(actual.truncated)
        XCTAssertNil(actual.reservoir)
        XCTAssertNil(actual.storage)
        XCTAssertTrue(actual.activeAlarms.isEmpty)
    }

    func testNotificationWithoutFieldsIsNotTruncated() throws {
        let packet = NotificationPacket()
        packet.totalData = Data([98, 0, 0])

        let actual = packet.parseResponse()
        XCTAssertEqual(actual.state, .reservoirEmpty)
        XCTAssertFalse(actual.truncated)
    }

    func testNotificationShorterThanTheHeader() throws {
        let packet = NotificationPacket()
        packet.totalData = Data([98, 0x20])

        XCTAssertTrue(packet.hasEnoughData)

        let actual = packet.parseResponse()
        XCTAssertEqual(actual.state, .reservoirEmpty)
        XCTAssertTrue(actual.truncated)
    }

    func testBolusProgress() throws {
        let response = Data([32, 34, 16, 0, 3, 0, 198, 12, 0, 0, 0, 0, 0])
        let packet = NotificationPacket()

        packet.totalData = response

        let actual = packet.parseResponse()
        XCTAssertEqual(actual.state, .active)
        XCTAssertEqual(actual.bolus?.completed, false)
        XCTAssertEqual(actual.bolus?.delivered ?? 0, 0.15, accuracy: 0.01)
        XCTAssertEqual(actual.reservoir ?? 0, 163.50, accuracy: 0.01)
    }

    func testStateOnlyNotification() {
        let packet = NotificationPacket()
        packet.totalData = Data([98])
        XCTAssertTrue(packet.hasEnoughData)
        let response = packet.parseResponse()
        XCTAssertEqual(response.state, .reservoirEmpty)
        XCTAssertFalse(response.truncated)
    }

    func testEmptyNotificationIsRejectedWithoutTrapping() {
        let packet = NotificationPacket()
        XCTAssertFalse(packet.hasEnoughData)
        XCTAssertTrue(packet.parseResponse().truncated)
    }

    func testOutOfRangeFieldDiscardsEntirePayloadButKeepsState() {
        let payloads: [[UInt8]] = [
            [98, 0x22, 0, 0, 0xE9, 3, 20, 0],
            [98, 0x28, 0, 6, 1, 0, 14, 0, 0, 0, 0, 0, 0x21, 3, 0, 20, 0],
            [98, 0x22, 0, 0, 3, 0, 0x41, 0x1F]
        ]
        for payload in payloads {
            let packet = NotificationPacket()
            packet.totalData = Data(payload)
            let response = packet.parseResponse()
            XCTAssertEqual(response.state, .reservoirEmpty)
            XCTAssertTrue(response.invalidPayload)
            XCTAssertFalse(response.truncated)
            XCTAssertNil(response.bolus)
            XCTAssertNil(response.basal)
            XCTAssertNil(response.reservoir)
        }
    }

    func testValidationAcceptsBoundaryValues() {
        let response = SynchronizePacketResponse(
            state: .active, bolus: BolusData(type: 0, completed: true, delivered: 50),
            basal: BasalData(type: .ABSOLUTE_TEMP, sequence: 1, patchId: 14, startTime: Date(), rate: 40, delivery: 0),
            reservoir: 400, storage: StorageData(sequence: 1, patchId: 14), activeAlarms: []
        ).validated(expectedPatchId: 14)
        XCTAssertFalse(response.invalidPayload)
        XCTAssertEqual(response.reservoir, 400)
        XCTAssertEqual(response.basal?.rate, 40)
        XCTAssertEqual(response.bolus?.delivered, 50)
    }

    func testMismatchedPatchDiscardsAllFields() {
        for basalPatch in [14.0, 15.0] {
            let response = SynchronizePacketResponse(
                state: .reservoirEmpty,
                basal: BasalData(type: .ABSOLUTE_TEMP, sequence: 1, patchId: basalPatch, startTime: Date(), rate: 2, delivery: 0),
                reservoir: 20, storage: StorageData(sequence: 1, patchId: basalPatch == 14 ? 15 : 14), activeAlarms: []
            )
            let rejected = response.validated(expectedPatchId: 14)
            XCTAssertTrue(rejected.invalidPayload)
            XCTAssertEqual(rejected.state, .reservoirEmpty)
            XCTAssertNil(rejected.basal)
            XCTAssertNil(rejected.storage)
            XCTAssertNil(rejected.reservoir)
            XCTAssertFalse(response.validated().invalidPayload)
        }
    }

    func testBasalFieldOfTypeNoneAsItsTypeByteAlone() {
        let packet = NotificationPacket()
        packet.totalData = FakeMedtrumLink.bytes("6228130000006b061201040100000000000000")

        let actual = packet.parseResponse()
        XCTAssertEqual(actual.state, .reservoirEmpty)
        XCTAssertFalse(actual.truncated)
        XCTAssertFalse(actual.invalidPayload)
        XCTAssertNil(actual.basal)
        XCTAssertEqual(actual.reservoir, 0)
        XCTAssertEqual(actual.storage?.sequence, 1643)
        XCTAssertEqual(actual.storage?.patchId, 274)
        XCTAssertEqual(actual.activeAlarms, [.PumpLowReservoir, .ReservoirEmpty])
    }

    func testBasalFieldOfTypeNoneAsItsTypeByteAloneAfterOtherFields() {
        let suspendedAt = Date.fromMedtrumSeconds(400_000_000)
        let storage = Data([0x6B, 0x06, 0x12, 0x01])
        let packets: [(mask: [UInt8], bolus: Data)] = [([0x09, 0x01], Data()), ([0x0B, 0x01], Data([0x80, 0x06, 0x00]))]
        for (mask, bolus) in packets {
            let packet = NotificationPacket()
            packet.totalData = Data([98] + mask) + suspendedAt.toMedtrumSeconds() + bolus + Data([0]) + storage

            let actual = packet.parseResponse()
            XCTAssertFalse(actual.truncated)
            XCTAssertNil(actual.basal)
            XCTAssertEqual(actual.suspendTime, suspendedAt)
            XCTAssertEqual(actual.storage?.sequence, 1643)
            XCTAssertEqual(actual.storage?.patchId, 274)
            if !bolus.isEmpty {
                XCTAssertEqual(actual.bolus?.completed, true)
                XCTAssertEqual(actual.bolus?.delivered ?? 0, 0.3, accuracy: 0.001)
            }
        }
    }

    func testBasalFieldOfTypeNoneInFull() {
        let packet = NotificationPacket()
        packet.totalData = Data([98, 0x28, 0x00, 0, 1, 0, 14, 0, 0, 0, 0, 0, 0, 0, 0, 20, 0])

        let actual = packet.parseResponse()
        XCTAssertFalse(actual.truncated)
        XCTAssertEqual(actual.basal?.type, BasalType.NONE)
        XCTAssertEqual(actual.basal?.sequence, 1)
        XCTAssertEqual(actual.basal?.patchId, 14)
        XCTAssertEqual(actual.reservoir ?? 0, 1.0, accuracy: 0.001)
    }

    func testShortPayloadIsStillTruncated() {
        for hex in [
            "6228130000006b0612010401000000000000",
            "6228130600006b061201040100000000000000"
        ] {
            let packet = NotificationPacket()
            packet.totalData = FakeMedtrumLink.bytes(hex)

            let actual = packet.parseResponse()
            XCTAssertTrue(actual.truncated, hex)
            XCTAssertNil(actual.storage, hex)
            XCTAssertNil(actual.reservoir, hex)
            XCTAssertNil(actual.basal, hex)
        }
    }

    func testAlarmBitOfLowReservoirFromDevice() {
        let packet = NotificationPacket()
        packet.totalData = FakeMedtrumLink.bytes("2022038013008e018605120104000000")

        let actual = packet.parseResponse()
        XCTAssertFalse(actual.truncated)
        XCTAssertEqual(actual.reservoir ?? 0, 19.9, accuracy: 0.001)
        XCTAssertEqual(actual.storage?.sequence, 1414)
        XCTAssertEqual(actual.activeAlarms, [.PumpLowReservoir])
    }

    private func alarms(_ flags: UInt16, file: StaticString = #filePath, line: UInt = #line) -> [AlarmState] {
        let packet = NotificationPacket()
        packet.totalData = Data([32, 0x00, 0x02, UInt8(flags & 0xFF), UInt8(flags >> 8), 0, 0])
        let actual = packet.parseResponse()
        XCTAssertFalse(actual.truncated, file: file, line: line)
        return actual.activeAlarms
    }

    func testAlarmBit0IsNone() {
        XCTAssertEqual(alarms(0x0001), [])
        XCTAssertEqual(alarms(0x0000), [])
    }

    func testAlarmBit1IsLowBattery() {
        XCTAssertEqual(alarms(0x0002), [.PumpLowBattery])
    }

    func testAlarmBit2IsLowReservoir() {
        XCTAssertEqual(alarms(0x0004), [.PumpLowReservoir])
    }

    func testAlarmBit3IsExpiresSoon() {
        XCTAssertEqual(alarms(0x0008), [.PumpExpiresSoon])
    }

    func testAlarmBit8IsReservoirEmpty() {
        XCTAssertEqual(alarms(0x0100), [.ReservoirEmpty])
    }

    func testAlarmBitsCombined() {
        XCTAssertEqual(alarms(0x000F), [.PumpLowBattery, .PumpLowReservoir, .PumpExpiresSoon])
        XCTAssertEqual(alarms(0x010A), [.PumpLowBattery, .PumpExpiresSoon, .ReservoirEmpty])
        XCTAssertEqual(alarms(0xFEF1), [])
        XCTAssertEqual(alarms(0xFFF1), [.ReservoirEmpty])
    }
}
