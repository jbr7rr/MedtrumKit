import Foundation

public struct BolusFinalWithoutRecord: RawRepresentable, Equatable {
    public typealias RawValue = [String: Any]

    public let units: Double
    public let delivered: Double
    public let sentAt: Date
    public let pumpStartTime: Date?
    public let recordSequence: Int?
    public let taken: PossibleBolusRecord?
    public let datedByItsAnswer: Bool

    public init(
        units: Double,
        delivered: Double,
        sentAt: Date,
        pumpStartTime: Date?,
        recordSequence: Int?,
        taken: PossibleBolusRecord? = nil,
        datedByItsAnswer: Bool = false
    ) {
        self.units = units
        self.delivered = delivered
        self.sentAt = sentAt
        self.pumpStartTime = pumpStartTime
        self.recordSequence = recordSequence
        self.taken = taken
        self.datedByItsAnswer = datedByItsAnswer
    }

    public init?(rawValue: RawValue) {
        guard let units = rawValue["units"] as? Double, let sentAt = rawValue["sentAt"] as? Date else {
            return nil
        }
        self.init(
            units: units,
            delivered: rawValue["delivered"] as? Double ?? units,
            sentAt: sentAt,
            pumpStartTime: rawValue["pumpStartTime"] as? Date,
            recordSequence: rawValue["recordSequence"] as? Int,
            taken: (rawValue["taken"] as? PossibleBolusRecord.RawValue).flatMap(PossibleBolusRecord.init(rawValue:)),
            datedByItsAnswer: rawValue["datedByItsAnswer"] as? Bool ?? false
        )
    }

    public var rawValue: RawValue {
        var value: RawValue = ["units": units, "delivered": delivered, "sentAt": sentAt]
        value["pumpStartTime"] = pumpStartTime
        value["recordSequence"] = recordSequence
        value["taken"] = taken?.rawValue
        if datedByItsAnswer {
            value["datedByItsAnswer"] = true
        }
        return value
    }
}

public struct PossibleBolusRecord: RawRepresentable, Equatable {
    public typealias RawValue = [String: Any]

    public let sequence: Int
    public let amount: Double
    public let delivered: Double
    public let startTime: Date

    public init(sequence: Int, amount: Double, delivered: Double, startTime: Date) {
        self.sequence = sequence
        self.amount = amount
        self.delivered = delivered
        self.startTime = startTime
    }

    public init?(rawValue: RawValue) {
        guard let sequence = rawValue["sequence"] as? Int, let amount = rawValue["amount"] as? Double,
              let delivered = rawValue["delivered"] as? Double, let startTime = rawValue["startTime"] as? Date
        else {
            return nil
        }
        self.init(sequence: sequence, amount: amount, delivered: delivered, startTime: startTime)
    }

    public var rawValue: RawValue {
        ["sequence": sequence, "amount": amount, "delivered": delivered, "startTime": startTime]
    }
}
