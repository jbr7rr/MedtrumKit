import LoopKit

public struct UncertainDelivery: RawRepresentable, Equatable {
    public typealias RawValue = [String: Any]

    public enum Kind: String {
        case bolus
        case tempBasal
        case tempBasalCancel
    }

    public enum Cause: String {
        case unanswered
        case endNotSeen
        case appRestarted
        case patchDeactivated
        case unknownSegment
        case stalled
    }

    public enum Outcome: String {
        case byRecord
        case byEstimate
        case neverRan
        case notConfirmed
        case final
        case untracked
        case notCounted
    }

    public enum Phase: Equatable {
        case countedInFull
        case countedAs(Double)
        case notReported
        case awaitingRecord
        case countedRunning
        case stillRunning
        case settled(Outcome)
    }

    public let kind: Kind
    public internal(set) var cause: Cause
    public let sentAt: Date
    public let amount: Double
    public let duration: TimeInterval?
    public let notedAt: Date
    public internal(set) var outcome: Outcome?
    public internal(set) var delivered: Double?
    public internal(set) var record: Int?
    public internal(set) var settledAt: Date?
    public internal(set) var cancelDidNotStop = false
    public internal(set) var stalledFor: TimeInterval?
    public internal(set) var stallResumed = false

    public init(kind: Kind, cause: Cause, sentAt: Date, amount: Double, duration: TimeInterval? = nil, notedAt: Date) {
        self.kind = kind
        self.cause = cause
        self.sentAt = sentAt
        self.amount = amount
        self.duration = duration
        self.notedAt = notedAt
    }

    public init?(rawValue: RawValue) {
        guard let kind = (rawValue["kind"] as? String).flatMap(Kind.init(rawValue:)),
              let cause = (rawValue["cause"] as? String).flatMap(Cause.init(rawValue:)),
              let sentAt = rawValue["sentAt"] as? Date, let amount = rawValue["amount"] as? Double,
              let notedAt = rawValue["notedAt"] as? Date
        else {
            return nil
        }
        self.init(
            kind: kind,
            cause: cause,
            sentAt: sentAt,
            amount: amount,
            duration: rawValue["duration"] as? TimeInterval,
            notedAt: notedAt
        )
        outcome = (rawValue["outcome"] as? String).flatMap(Outcome.init(rawValue:))
        delivered = rawValue["delivered"] as? Double
        record = rawValue["record"] as? Int
        settledAt = rawValue["settledAt"] as? Date
        cancelDidNotStop = rawValue["cancelDidNotStop"] as? Bool ?? false
        stalledFor = rawValue["stalledFor"] as? TimeInterval
        stallResumed = rawValue["stallResumed"] as? Bool ?? false
    }

    public var rawValue: RawValue {
        var raw: RawValue = [
            "kind": kind.rawValue,
            "cause": cause.rawValue,
            "sentAt": sentAt,
            "amount": amount,
            "notedAt": notedAt
        ]
        raw["duration"] = duration
        raw["outcome"] = outcome?.rawValue
        raw["delivered"] = delivered
        raw["record"] = record
        raw["settledAt"] = settledAt
        if cancelDidNotStop {
            raw["cancelDidNotStop"] = true
        }
        raw["stalledFor"] = stalledFor
        if stallResumed {
            raw["stallResumed"] = true
        }
        return raw
    }

    public var isSettled: Bool {
        outcome != nil
    }

    static let keptSettled: TimeInterval = .hours(24)

    static func kept(_ deliveries: [UncertainDelivery], at now: Date) -> [UncertainDelivery] {
        deliveries.filter { delivery in
            guard delivery.isSettled else {
                return true
            }
            return now.timeIntervalSince(delivery.settledAt ?? delivery.notedAt) <= keptSettled
        }
    }

    func isOf(_ dose: UnfinalizedDose) -> Bool {
        isOf(DoseKey(dose))
    }

    func isOf(_ key: DoseKey) -> Bool {
        guard (kind == .bolus) == (key.type == .bolus), key.type == .bolus || key.type == .tempBasal else {
            return false
        }
        return abs(key.sentAt.timeIntervalSince(sentAt)) < 0.1
    }

    struct DoseKey {
        let type: DoseType
        let sentAt: Date

        init(_ dose: UnfinalizedDose) {
            type = dose.type
            sentAt = dose.snapshot.sentAt ?? dose.startDate
        }
    }
}
