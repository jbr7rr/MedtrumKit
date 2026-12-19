import Foundation

enum PumpRecord {
    case bolus(BolusRecord)
    case basal(BasalRecord)
    case tdd(TddRecord)
    case event(EventRecord)
    case unhandled(type: UInt8)
    case invalid
    case truncated(type: UInt8, size: Int)
}

struct BolusRecord {
    let type: BolusType
    let wizard: Bool
    let cause: UInt8
    let startTime: Date
    let normalAmount: Double
    let normalDelivered: Double
    let extendedAmount: Double
    let extendedDuration: TimeInterval
    let extendedDelivered: Double
    let carbs: UInt64
    let glucose: UInt64
    let iob: UInt64
}

struct BasalRecord {
    let type: BasalType
    let endReason: BasalEndReason?
    let rawEndReason: UInt8
    let startTime: Date
    let endTime: Date
    let rate: Double
    let delivered: Double
    let percent: UInt64

    var duration: TimeInterval {
        endTime.timeIntervalSince(startTime)
    }
}

struct TddRecord {
    let timestamp: Date
    let timeZoneOffset: UInt64
    let minutes: UInt64
    let total: Float
    let basal: Float
    let glucose: Float

    var bolus: Float {
        total - basal
    }

    var signedTimeZoneOffset: Int {
        Int(Int16(truncatingIfNeeded: timeZoneOffset))
    }
}

enum EventRecord {
    case alarm(AlarmRecord)
    case resumed(ResumedRecord)
    case dailySnapshot(DailySnapshotRecord)
    case baseCounters(BaseCountersRecord)
}

struct AlarmRecord {
    let patchAge: UInt64
    let timestamp: Date
    let bit: UInt8
    let unknown1: UInt64
    let unknown2: UInt64

    var name: String? {
        switch bit {
        case 1: "low battery"
        case 2: "low reservoir"
        case 3: "expires soon"
        case 4: "delivery suspended"
        case 6: "occlusion"
        case 8: "reservoir empty"
        case 10: "patch fault"
        default: nil
        }
    }
}

struct ResumedRecord {
    let timestamp: Date
}

struct DailySnapshotRecord {
    let timestamp: Date
    let timeZoneOffset: Int
    let a: Float
    let b: Float
}

struct BaseCountersRecord {
    let timestamp: Date
    let lifetimeSteps: UInt64
    let operatingHours: UInt64
    let patchesUsed: UInt64

    var lifetimeInsulin: Double {
        Double(lifetimeSteps) * 0.05
    }

    var lifetimeWholeUnits: UInt64 {
        lifetimeSteps / 20
    }
}

struct GetRecordResponse {
    let sequence: Int
    let patchId: UInt64
    let serial: UInt64
    let record: PumpRecord
    let raw: Data
}

class GetRecordPacket: MedtrumBasePacket, MedtrumBasePacketProtocol {
    typealias T = GetRecordResponse

    let commandType: UInt8 = CommandType.GET_RECORD

    private static let headerOffset = 6
    private static let recordLengthOffset = 7
    private static let recordHeaderSize = 12
    private static let recordCrcSize = 4
    private static let typeOffset = 8
    private static let serialOffset = 10
    private static let patchIdOffset = 14
    private static let sequenceOffset = 16
    private static let dataOffset = 18

    private static let validHeader: UInt8 = 0xAA

    private static let bolusRecord: UInt8 = 1
    private static let bolusRecordAlt: UInt8 = 65
    private static let basalRecord: UInt8 = 2
    private static let basalRecordAlt: UInt8 = 66
    private static let alarmRecord: UInt8 = 3
    private static let resumedRecord: UInt8 = 8
    private static let tddRecord: UInt8 = 9
    private static let dailySnapshotRecord: UInt8 = 10
    private static let baseCountersRecord: UInt8 = 12

    static func name(forRecordType type: UInt8) -> String {
        switch type {
        case bolusRecord,
             bolusRecordAlt: "BOLUS"
        case basalRecord,
             basalRecordAlt: "BASAL"
        case alarmRecord: "ALARM"
        case 4: "AUTO"
        case 5: "TIME_SYNC"
        case 6: "AUTO1"
        case 7: "AUTO2"
        case resumedRecord: "RESUMED"
        case tddRecord: "TDD"
        case dailySnapshotRecord: "DAILY"
        case baseCountersRecord: "BASE"
        default: "UNKNOWN"
        }
    }

    private static let bolusRecordSize = 24
    private static let basalRecordSize = 16
    private static let tddRecordSize = 24
    private static let alarmRecordSize = 16
    private static let resumedRecordSize = 8
    private static let dailySnapshotRecordSize = 16
    private static let baseCountersRecordSize = 12

    let mimimumDataSize: Int = GetRecordPacket.dataOffset

    private let recordIndex: Int
    private let patchId: UInt64

    init(recordIndex: Int, patchId: UInt64) {
        self.recordIndex = recordIndex
        self.patchId = patchId
    }

    func getRequestBytes() -> Data {
        UInt64(recordIndex).toData(length: 2) + patchId.toData(length: 2)
    }

    func parseResponse() -> GetRecordResponse {
        GetRecordResponse(
            sequence: Int(field(Self.sequenceOffset, 2)),
            patchId: field(Self.patchIdOffset, 2),
            serial: field(Self.serialOffset, 4),
            record: parseRecord(),
            raw: totalData
        )
    }

    static func decode(raw: Data) -> GetRecordResponse? {
        guard raw.count >= dataOffset else {
            return nil
        }
        let packet = GetRecordPacket(recordIndex: 0, patchId: 0)
        packet.totalData = Data(raw)
        return packet.parseResponse()
    }

    private func parseRecord() -> PumpRecord {
        guard totalData[Self.headerOffset] == Self.validHeader else {
            return .invalid
        }

        let type = totalData[Self.typeOffset]
        switch type {
        case Self.bolusRecord,
             Self.bolusRecordAlt:
            guard has(Self.bolusRecordSize) else {
                return .truncated(type: type, size: totalData.count)
            }
            return .bolus(parseBolusRecord())

        case Self.basalRecord,
             Self.basalRecordAlt:
            guard has(Self.basalRecordSize) else {
                return .truncated(type: type, size: totalData.count)
            }
            return .basal(parseBasalRecord())

        case Self.tddRecord:
            guard has(Self.tddRecordSize) else {
                return .truncated(type: type, size: totalData.count)
            }
            return .tdd(parseTddRecord())

        case Self.alarmRecord:
            guard hasEventPayload(Self.alarmRecordSize) else {
                return .unhandled(type: type)
            }
            return .event(.alarm(parseAlarmRecord()))

        case Self.resumedRecord:
            guard hasEventPayload(Self.resumedRecordSize) else {
                return .unhandled(type: type)
            }
            return .event(.resumed(parseResumedRecord()))

        case Self.dailySnapshotRecord:
            guard hasEventPayload(Self.dailySnapshotRecordSize) else {
                return .unhandled(type: type)
            }
            return .event(.dailySnapshot(parseDailySnapshotRecord()))

        case Self.baseCountersRecord:
            guard hasEventPayload(Self.baseCountersRecordSize) else {
                return .unhandled(type: type)
            }
            return .event(.baseCounters(parseBaseCountersRecord()))

        default:
            return .unhandled(type: type)
        }
    }

    private func parseBolusRecord() -> BolusRecord {
        let typeAndWizard = data(0)

        return BolusRecord(
            type: BolusType(rawValue: typeAndWizard & 0x0F) ?? .NONE,
            wizard: typeAndWizard & 0xF0 != 0,
            cause: data(1),
            startTime: Date.fromMedtrumSeconds(data(4, 4)),
            normalAmount: Double(data(8, 2)) * 0.05,
            normalDelivered: Double(data(10, 2)) * 0.05,
            extendedAmount: Double(data(12, 2)) * 0.05,
            extendedDuration: .minutes(Double(data(14, 2))),
            extendedDelivered: Double(data(16, 2)) * 0.05,
            carbs: data(18, 2),
            glucose: data(20, 2),
            iob: data(22, 2)
        )
    }

    private func parseBasalRecord() -> BasalRecord {
        let rawEndReason = data(9)

        return BasalRecord(
            type: BasalType(rawValue: data(8)) ?? .NONE,
            endReason: BasalEndReason(rawValue: rawEndReason),
            rawEndReason: rawEndReason,
            startTime: Date.fromMedtrumSeconds(data(0, 4)),
            endTime: Date.fromMedtrumSeconds(data(4, 4)),
            rate: Double(data(10, 2)) * 0.05,
            delivered: Double(data(12, 2)) * 0.05,
            percent: data(14, 2)
        )
    }

    private func parseTddRecord() -> TddRecord {
        TddRecord(
            timestamp: Date.fromMedtrumSeconds(data(0, 4)),
            timeZoneOffset: data(4, 2),
            minutes: data(6, 2),
            total: float(12),
            basal: float(16),
            glucose: float(20)
        )
    }

    private func parseAlarmRecord() -> AlarmRecord {
        AlarmRecord(
            patchAge: data(0, 4),
            timestamp: Date.fromMedtrumSeconds(data(4, 4)),
            bit: data(8),
            unknown1: data(12, 2),
            unknown2: data(14, 2)
        )
    }

    private func parseResumedRecord() -> ResumedRecord {
        ResumedRecord(timestamp: Date.fromMedtrumSeconds(data(4, 4)))
    }

    private func parseDailySnapshotRecord() -> DailySnapshotRecord {
        DailySnapshotRecord(
            timestamp: Date.fromMedtrumSeconds(data(0, 4)),
            timeZoneOffset: Int(Int16(truncatingIfNeeded: data(4, 2))),
            a: float(8),
            b: float(12)
        )
    }

    private func parseBaseCountersRecord() -> BaseCountersRecord {
        BaseCountersRecord(
            timestamp: Date.fromMedtrumSeconds(data(0, 4)),
            lifetimeSteps: data(4, 4),
            operatingHours: data(8, 2),
            patchesUsed: data(10, 2)
        )
    }

    private func hasEventPayload(_ size: Int) -> Bool {
        let payload = Int(totalData[Self.recordLengthOffset]) - Self.recordHeaderSize - Self.recordCrcSize
        return payload >= size && has(size)
    }

    private func has(_ size: Int) -> Bool {
        totalData.count >= Self.dataOffset + size
    }

    private func field(_ offset: Int, _ length: Int) -> UInt64 {
        totalData.subdata(in: offset ..< offset + length).toUInt64()
    }

    private func data(_ offset: Int, _ length: Int) -> UInt64 {
        field(Self.dataOffset + offset, length)
    }

    private func data(_ offset: Int) -> UInt8 {
        totalData[Self.dataOffset + offset]
    }

    private func float(_ offset: Int) -> Float {
        totalData.subdata(in: Self.dataOffset + offset ..< Self.dataOffset + offset + 4).toFloat()
    }
}
