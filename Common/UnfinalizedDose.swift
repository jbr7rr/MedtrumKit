import Foundation
import LoopKit

public class UnfinalizedDose {
    public typealias RawValue = [String: Any]

    private let logger = MedtrumLogger(category: "UnfinalizedDose")

    public let type: DoseType
    public let startDate: Date
    public let estimatedEndDate: Date
    public let value: Double
    public let insulinType: InsulinType?
    public let automatic: Bool
    public var decisionId: UUID?

    public enum FinishReason: String {
        /// The patch reported the bolus complete, with what it delivered - or the temp basal ran its course
        case completed
        /// Stopped on our request: a cancelled bolus, a temp basal cancelled, replaced or suspended
        case cancelled
        /// The bolus was over by the time we heard from the patch again, and we never saw how it ended
        case completionNotSeen
        /// The patch session ended under it. Its record is unreachable, so it is finalized at once.
        case interrupted
    }

    public enum Confirmation: String {
        case confirmed
        /// Its command went out and no usable answer came back: the patch may or may not be delivering it. Never sent
        /// again. A bolus is reported running, counted in full, until a notification shows it delivering or its
        /// deadline passes. A temp basal is kept unreported (`MedtrumPumpState.unconfirmedTempBasal`) until a status
        /// or its record shows it ran, or every record the patch told of long enough after it ended at the latest was
        /// read.
        case uncertain
    }

    /// A running bolus's end is estimated, and an end we never saw extrapolated, at this rate. Patches were seen
    /// delivering at 0.77–1.67 U/min, so on a slow patch the estimated end is early: 3 U ran about 55 s past it at
    /// 0.77 U/min. Deadlines go by `deadlineBolusUnitsPerMinute`, not this.
    static let observedBolusUnitsPerMinute = 1.0

    /// What a bolus's deadline assumes the patch delivers at least - slow patches reach 0.77 U/min - plus
    /// `deliveryGrace`. Only matters once the link was lost: a late deadline costs nothing in insulin.
    static let deadlineBolusUnitsPerMinute = 0.5
    static let deliveryGrace: TimeInterval = .minutes(2)

    public struct RecordedPart: Equatable {
        public let sequence: Int
        public let patchId: UInt64
        public let start: Date
        public let end: Date
        public let delivered: Double

        public init(sequence: Int, patchId: UInt64, start: Date, end: Date, delivered: Double) {
            self.sequence = sequence
            self.patchId = patchId
            self.start = start
            self.end = end
            self.delivered = delivered
        }

        init?(rawValue: [String: Any]) {
            guard let sequence = rawValue["sequence"] as? Int, let patchId = rawValue["patchId"] as? Int,
                  let start = rawValue["start"] as? Date, let end = rawValue["end"] as? Date,
                  let delivered = rawValue["delivered"] as? Double
            else {
                return nil
            }
            self.init(sequence: sequence, patchId: UInt64(patchId), start: start, end: end, delivered: delivered)
        }

        var rawValue: [String: Any] {
            ["sequence": sequence, "patchId": Int(patchId & 0xFFFF), "start": start, "end": end, "delivered": delivered]
        }
    }

    public struct State {
        public fileprivate(set) var deliveredUnits: Double = 0

        public fileprivate(set) var pumpStartTime: Date?

        public fileprivate(set) var finishReason: FinishReason?
        public fileprivate(set) var finishedAt: Date?
        public fileprivate(set) var observedEndDate: Date?
        public fileprivate(set) var lastProgressAt: Date?
        public fileprivate(set) var lastProgressUnits: Double?
        public fileprivate(set) var lastProgressUptime: TimeInterval?

        public fileprivate(set) var recordMatchDisabled = false

        public fileprivate(set) var statusDelivery: Double?
        public fileprivate(set) var statusDeliveryReceivedAt: Date?

        public fileprivate(set) var recordedParts: [RecordedPart] = []

        public fileprivate(set) var endedOpen = false
        public fileprivate(set) var endRecord: Int?
        public fileprivate(set) var patchEndTime: Date?
        public fileprivate(set) var endReadLastRecord: Int?
        public fileprivate(set) var endReadPatchEnd: Date?
        public fileprivate(set) var endReadAwaitsRecord = false

        public fileprivate(set) var finalDeliveredUnits: Double?
        public fileprivate(set) var finalEndDate: Date?
        public fileprivate(set) var finalizedAt: Date?

        public fileprivate(set) var confirmation: Confirmation = .confirmed
        public fileprivate(set) var uncertaintyReported = false
        public fileprivate(set) var sessionEndAlertPending = false

        public fileprivate(set) var sentAt: Date?
        public fileprivate(set) var sentUptime: TimeInterval?
        public fileprivate(set) var writtenAt: Date?
        public fileprivate(set) var writtenUptime: TimeInterval?
        public fileprivate(set) var sequenceAtSend: Int?
        public fileprivate(set) var sequencePatchId: Int?
        public fileprivate(set) var recordSequence: Int?
        public fileprivate(set) var answeredRecordTaken = false
        public fileprivate(set) var recordsReadThrough: Int?
        public fileprivate(set) var possibleRecord: Int?
        public fileprivate(set) var priorSegmentStart: Date?
        public fileprivate(set) var laterSegmentStart: Date?
        public fileprivate(set) var shownRunningFrom: Date?
        public fileprivate(set) var stopUnansweredAt: Date?
        public fileprivate(set) var basalBefore: Date?
        public fileprivate(set) var basalBeforeOnPatch: Date?
        public fileprivate(set) var firstSegmentUncertain = false

        public var isFinished: Bool {
            finishedAt != nil
        }

        public var isFinalized: Bool {
            finalEndDate != nil
        }

        @discardableResult fileprivate mutating func raiseAfterEnd(to delivered: Double) -> Bool {
            guard isFinished, !isFinalized, delivered > deliveredUnits else {
                return false
            }
            deliveredUnits = delivered
            return true
        }
    }

    private let locked = Locked(State())

    public var snapshot: State {
        locked.value
    }

    public var deliveredUnits: Double { snapshot.deliveredUnits }
    public var pumpStartTime: Date? { snapshot.pumpStartTime }
    public var finishReason: FinishReason? { snapshot.finishReason }
    public var finishedAt: Date? { snapshot.finishedAt }
    public var observedEndDate: Date? { snapshot.observedEndDate }
    public var lastProgressAt: Date? { snapshot.lastProgressAt }
    public var lastProgressUnits: Double? { snapshot.lastProgressUnits }
    public var recordMatchDisabled: Bool { snapshot.recordMatchDisabled }
    public var finalDeliveredUnits: Double? { snapshot.finalDeliveredUnits }
    public var finalEndDate: Date? { snapshot.finalEndDate }
    public var finalizedAt: Date? { snapshot.finalizedAt }
    public var isFinished: Bool { snapshot.isFinished }
    public var isFinalized: Bool { snapshot.isFinalized }
    public var confirmation: Confirmation { snapshot.confirmation }
    public var sentAt: Date? { snapshot.sentAt }
    public var recordSequence: Int? { snapshot.recordSequence }

    public init(
        units: Double,
        duration: TimeInterval,
        activationType: BolusActivationType,
        insulinType: InsulinType?,
        confirmation: Confirmation = .confirmed,
        startDate: Date = Date.now
    ) {
        type = .bolus
        value = units
        self.startDate = startDate
        estimatedEndDate = startDate.addingTimeInterval(duration)
        self.insulinType = insulinType
        automatic = activationType.isAutomatic

        var state = State()
        state.confirmation = confirmation
        locked.value = state
    }

    public init(basalRate: Double, insulinType: InsulinType?, startDate: Date = Date.now) {
        type = .basal
        value = basalRate
        self.startDate = startDate
        estimatedEndDate = startDate
        self.insulinType = insulinType
        automatic = false
    }

    public init(
        tempRate: Double,
        duration: TimeInterval,
        insulinType: InsulinType?,
        automatic: Bool,
        confirmation: Confirmation = .confirmed,
        startDate: Date = Date.now
    ) {
        type = .tempBasal
        value = tempRate
        self.startDate = startDate
        self.insulinType = insulinType
        estimatedEndDate = startDate.addingTimeInterval(duration)
        self.automatic = automatic

        var state = State()
        state.confirmation = confirmation
        locked.value = state
    }

    public init(suspendStartTime: Date) {
        type = .suspend
        value = 0
        startDate = suspendStartTime
        estimatedEndDate = startDate
        automatic = false
        insulinType = nil
    }

    public init(resumeStartTime: Date, insulinType: InsulinType?) {
        type = .resume
        value = 0
        startDate = resumeStartTime
        estimatedEndDate = startDate
        self.insulinType = insulinType
        automatic = false
    }

    public init?(rawValue: RawValue) {
        if let rawType = rawValue["type"] as? DoseType.RawValue, let type = DoseType(rawValue: rawType) {
            self.type = type
        } else {
            logger.warning("Couldn't convert type")
            return nil
        }

        if let value = rawValue["value"] as? Double {
            self.value = value
        } else {
            logger.warning("Couldn't convert value")
            return nil
        }

        if let rawStartDate = rawValue["startDate"] as? Date {
            startDate = rawStartDate
        } else {
            logger.warning("Couldn't convert startDate")
            return nil
        }

        if let rawEstimatedEndDate = rawValue["estimatedEndDate"] as? Date {
            estimatedEndDate = rawEstimatedEndDate
        } else {
            logger.warning("Couldn't convert estimatedEndDate")
            return nil
        }

        var state = State()

        if let rawDeliveredUnits = rawValue["deliveredUnits"] as? Double {
            state.deliveredUnits = rawDeliveredUnits
        } else {
            logger.warning("Couldn't convert deliveredUnits")
            return nil
        }

        if let rawInsulinType = rawValue["insulinType"] as? InsulinType.RawValue,
           let insulinType = InsulinType(rawValue: rawInsulinType)
        {
            self.insulinType = insulinType
        } else {
            insulinType = nil
        }

        if let rawAutomatic = rawValue["automatic"] as? Bool {
            automatic = rawAutomatic
        } else {
            logger.warning("Couldn't convert automatic")
            return nil
        }

        decisionId = (rawValue["decisionId"] as? String).flatMap(UUID.init(uuidString:))
        state.pumpStartTime = rawValue["pumpStartTime"] as? Date
        state.finishReason = (rawValue["finishReason"] as? FinishReason.RawValue).flatMap(FinishReason.init(rawValue:))
        state.finishedAt = rawValue["finishedAt"] as? Date
        state.observedEndDate = rawValue["observedEndDate"] as? Date
        state.lastProgressAt = rawValue["lastProgressAt"] as? Date
        state.lastProgressUnits = rawValue["lastProgressUnits"] as? Double
        state.recordMatchDisabled = rawValue["recordMatchDisabled"] as? Bool ?? false
        if let statusDeliveryReceivedAt = rawValue["statusDeliveryReceivedAt"] as? Date,
           let statusDelivery = rawValue["statusDelivery"] as? Double
        {
            state.statusDelivery = statusDelivery
            state.statusDeliveryReceivedAt = statusDeliveryReceivedAt
        }

        state.recordedParts = (rawValue["recordedParts"] as? [[String: Any]])?.compactMap(RecordedPart.init(rawValue:)) ?? []
        state.endedOpen = rawValue["endedOpen"] as? Bool ?? false
        state.endRecord = rawValue["endRecord"] as? Int
        state.patchEndTime = rawValue["patchEndTime"] as? Date
        state.endReadLastRecord = rawValue["endReadLastRecord"] as? Int
        state.endReadPatchEnd = rawValue["endReadPatchEnd"] as? Date
        state.endReadAwaitsRecord = rawValue["endReadAwaitsRecord"] as? Bool ?? false

        if let finalEndDate = rawValue["finalEndDate"] as? Date {
            state.finalEndDate = finalEndDate
            state.finalDeliveredUnits = rawValue["finalDeliveredUnits"] as? Double
            state.finalizedAt = rawValue["finalizedAt"] as? Date
        }

        state.confirmation = (rawValue["confirmation"] as? Confirmation.RawValue).flatMap(Confirmation.init(rawValue:)) ??
            .confirmed
        state.uncertaintyReported = rawValue["uncertaintyReported"] as? Bool ?? false
        state.sessionEndAlertPending = rawValue["sessionEndAlertPending"] as? Bool ?? false
        state.sentAt = rawValue["sentAt"] as? Date ?? (type == .bolus ? startDate : nil)
        state.writtenAt = rawValue["writtenAt"] as? Date
        state.sequenceAtSend = rawValue["sequenceAtSend"] as? Int
        state.sequencePatchId = rawValue["sequencePatchId"] as? Int
        state.recordSequence = rawValue["recordSequence"] as? Int
        state.answeredRecordTaken = rawValue["answeredRecordTaken"] as? Bool ?? false
        state.recordsReadThrough = rawValue["recordsReadThrough"] as? Int
        state.possibleRecord = rawValue["possibleRecord"] as? Int
        state.priorSegmentStart = rawValue["priorSegmentStart"] as? Date
        state.laterSegmentStart = rawValue["laterSegmentStart"] as? Date
        state.shownRunningFrom = rawValue["shownRunningFrom"] as? Date
        state.stopUnansweredAt = rawValue["stopUnansweredAt"] as? Date
        state.basalBefore = rawValue["basalBefore"] as? Date
        state.basalBeforeOnPatch = rawValue["basalBeforeOnPatch"] as? Date
        state.firstSegmentUncertain = rawValue["firstSegmentUncertain"] as? Bool ?? false

        locked.value = state
    }

    public var rawValue: RawValue {
        let state = snapshot
        var raw: RawValue = [:]

        raw["type"] = type.rawValue
        raw["value"] = value
        raw["startDate"] = startDate
        raw["estimatedEndDate"] = estimatedEndDate
        raw["deliveredUnits"] = state.deliveredUnits
        raw["insulinType"] = insulinType?.rawValue
        raw["automatic"] = automatic
        raw["decisionId"] = decisionId?.uuidString
        raw["pumpStartTime"] = state.pumpStartTime
        raw["finishReason"] = state.finishReason?.rawValue
        raw["finishedAt"] = state.finishedAt
        raw["observedEndDate"] = state.observedEndDate
        raw["lastProgressAt"] = state.lastProgressAt
        raw["lastProgressUnits"] = state.lastProgressUnits
        if state.recordMatchDisabled {
            raw["recordMatchDisabled"] = true
        }
        raw["statusDelivery"] = state.statusDelivery
        raw["statusDeliveryReceivedAt"] = state.statusDeliveryReceivedAt
        if !state.recordedParts.isEmpty {
            raw["recordedParts"] = state.recordedParts.map(\.rawValue)
        }
        if state.endedOpen {
            raw["endedOpen"] = true
        }
        raw["endRecord"] = state.endRecord
        raw["patchEndTime"] = state.patchEndTime
        raw["endReadLastRecord"] = state.endReadLastRecord
        raw["endReadPatchEnd"] = state.endReadPatchEnd
        if state.endReadAwaitsRecord {
            raw["endReadAwaitsRecord"] = true
        }
        raw["finalDeliveredUnits"] = state.finalDeliveredUnits
        raw["finalEndDate"] = state.finalEndDate
        raw["finalizedAt"] = state.finalizedAt
        if state.confirmation != .confirmed {
            raw["confirmation"] = state.confirmation.rawValue
        }
        if state.uncertaintyReported {
            raw["uncertaintyReported"] = true
        }
        if state.sessionEndAlertPending {
            raw["sessionEndAlertPending"] = true
        }
        raw["sentAt"] = state.sentAt
        raw["writtenAt"] = state.writtenAt
        raw["sequenceAtSend"] = state.sequenceAtSend
        raw["sequencePatchId"] = state.sequencePatchId
        raw["recordSequence"] = state.recordSequence
        if state.answeredRecordTaken {
            raw["answeredRecordTaken"] = true
        }
        raw["recordsReadThrough"] = state.recordsReadThrough
        raw["possibleRecord"] = state.possibleRecord
        raw["priorSegmentStart"] = state.priorSegmentStart
        raw["laterSegmentStart"] = state.laterSegmentStart
        raw["shownRunningFrom"] = state.shownRunningFrom
        raw["stopUnansweredAt"] = state.stopUnansweredAt
        raw["basalBefore"] = state.basalBefore
        raw["basalBeforeOnPatch"] = state.basalBeforeOnPatch
        if state.firstSegmentUncertain {
            raw["firstSegmentUncertain"] = true
        }

        return raw
    }

    func isSameDose(as other: UnfinalizedDose) -> Bool {
        type == other.type && startDate == other.startDate
    }

    // MARK: - Transitions

    private func transition<Outcome>(_ change: (inout State) -> Outcome) -> Outcome {
        var result: Outcome?
        locked.mutate { state in
            result = change(&state)
        }
        return result!
    }

    func noteCommand(
        sentAt: Date,
        uptime: TimeInterval?,
        sequence: Int,
        patchId: Int? = nil,
        priorSegmentStart: Date? = nil,
        basalBefore: Date? = nil,
        basalBeforeOnPatch: Date? = nil
    ) {
        transition { state in
            state.basalBeforeOnPatch = basalBeforeOnPatch
            state.sentAt = sentAt
            state.sentUptime = uptime
            state.sequenceAtSend = sequence
            state.sequencePatchId = patchId
            state.priorSegmentStart = priorSegmentStart
            state.basalBefore = basalBefore
        }
    }

    func noteWritten(at: Date, uptime: TimeInterval?) {
        transition { state in
            state.writtenAt = at
            state.writtenUptime = uptime
        }
    }

    func noteAnswer(recordSequence: Int, pumpStartTime: Date? = nil) {
        transition { state in
            state.recordSequence = recordSequence
            state.pumpStartTime = pumpStartTime
        }
    }

    func noteAnsweredRecordTaken() -> Bool {
        transition { state in
            guard type == .bolus, !state.isFinalized, !state.answeredRecordTaken else {
                return false
            }
            state.answeredRecordTaken = true
            return true
        }
    }

    func noteRecordRead(_ sequence: Int) {
        transition { state in
            guard let sequenceAtSend = state.sequenceAtSend, sequence == (state.recordsReadThrough ?? sequenceAtSend) + 1 else {
                return
            }
            state.recordsReadThrough = sequence
        }
    }

    func notePossibleRecord(_ sequence: Int) {
        transition { state in
            state.possibleRecord = state.possibleRecord ?? sequence
        }
    }

    func noteLaterSegment(startingAt start: Date) {
        transition { state in
            state.laterSegmentStart = min(state.laterSegmentStart ?? start, start)
        }
    }

    func noteShownRunning(from start: Date) {
        transition { state in
            state.shownRunningFrom = state.shownRunningFrom ?? start
        }
    }

    @discardableResult func setPumpStartTime(_ time: Date) -> Bool {
        transition { state -> Bool in
            guard !state.isFinished, state.pumpStartTime == nil else {
                return false
            }
            state.pumpStartTime = time
            return true
        }
    }

    func forgetPumpStartTime() {
        transition { state in
            guard type != .tempBasal, type != .bolus else {
                return
            }
            state.pumpStartTime = nil
        }
    }

    @discardableResult func disableRecordMatch() -> Bool {
        transition { state -> Bool in
            guard !state.isFinished, !state.recordMatchDisabled else {
                return false
            }
            state.recordMatchDisabled = true
            return true
        }
    }

    @discardableResult func markStopUnanswered(at time: Date) -> Bool {
        transition { state -> Bool in
            guard type == .tempBasal, !state.isFinished else {
                return false
            }
            state.stopUnansweredAt = time
            return true
        }
    }

    @discardableResult func clearStopUnanswered() -> Bool {
        transition { state -> Bool in
            guard state.stopUnansweredAt != nil else {
                return false
            }
            state.stopUnansweredAt = nil
            return true
        }
    }

    @discardableResult func noteStatusDelivery(_ delivered: Double, receivedAt: Date) -> Bool {
        transition { state -> Bool in
            guard type == .tempBasal, !state.isFinished,
                  state.statusDeliveryReceivedAt.map({ receivedAt > $0 }) ?? true
            else {
                return false
            }
            state.statusDelivery = delivered
            state.statusDeliveryReceivedAt = receivedAt
            return true
        }
    }

    @discardableResult func keepRecordedPart(_ part: RecordedPart) -> Bool {
        transition { state -> Bool in
            guard type == .tempBasal, !state.isFinalized, !state.isFinished || state.endedOpen,
                  !state.recordedParts.contains(where: { $0.sequence == part.sequence })
            else {
                return false
            }
            state.recordedParts.append(part)
            return true
        }
    }

    func noteSessionEndAlertPending() {
        transition { state in
            state.sessionEndAlertPending = true
        }
    }

    func takeSessionEndAlert() -> Bool {
        transition { state -> Bool in
            guard state.sessionEndAlertPending else {
                return false
            }
            state.sessionEndAlertPending = false
            return true
        }
    }

    func noteUncertaintyReported() -> Bool {
        transition { state -> Bool in
            guard state.confirmation == .uncertain, !state.uncertaintyReported else {
                return false
            }
            state.uncertaintyReported = true
            return true
        }
    }

    @discardableResult func updateProgress(
        delivered: Double,
        at now: Date = Date.now,
        uptime: TimeInterval? = nil
    ) -> (taken: Bool, confirmed: Bool) {
        transition { state -> (taken: Bool, confirmed: Bool) in
            guard !state.isFinished else {
                state.raiseAfterEnd(to: delivered)
                return (false, false)
            }
            guard delivered >= state.deliveredUnits else {
                return (false, false)
            }
            if delivered != state.lastProgressUnits {
                state.lastProgressAt = now
                state.lastProgressUnits = delivered
                state.lastProgressUptime = uptime
            }
            state.deliveredUnits = delivered
            let confirmed = state.confirmation != .confirmed
            state.confirmation = .confirmed
            return (true, confirmed)
        }
    }

    @discardableResult func finish(
        _ reason: FinishReason,
        deliveredUnits delivered: Double? = nil,
        endedAt: Date?,
        at now: Date = Date.now
    ) -> Bool {
        transition { state -> Bool in
            guard !state.isFinished, !state.isFinalized else {
                if let delivered {
                    state.raiseAfterEnd(to: delivered)
                }
                return false
            }
            if let delivered, delivered > state.deliveredUnits {
                state.deliveredUnits = delivered
            }
            state.finishReason = reason
            state.finishedAt = now
            state.observedEndDate = endedAt
            if reason == .completed, type == .bolus {
                state.confirmation = .confirmed
            }
            return true
        }
    }

    func markFirstSegmentUncertain() {
        transition { state in
            state.firstSegmentUncertain = true
        }
    }

    func noteEndRecord(_ record: Int) {
        transition { state in
            guard !state.isFinished, !state.isFinalized else {
                return
            }
            state.endRecord = record
        }
    }

    @discardableResult func endOpen(at endedAt: Date, patchEnd: Date?, endRecord: Int?, at now: Date = Date.now) -> Bool {
        transition { state -> Bool in
            guard type == .tempBasal, !state.isFinished, !state.isFinalized else {
                return false
            }
            state.finishReason = endedAt >= estimatedEndDate ? .completed : .cancelled
            state.finishedAt = now
            state.observedEndDate = endedAt
            state.endedOpen = true
            state.endRecord = endRecord
            state.patchEndTime = patchEnd
            return true
        }
    }

    func noteEndRead(lastRecord: Int, patchEnd: Date?) {
        transition { state in
            guard type == .tempBasal, state.isFinished, !state.isFinalized, !state.endedOpen else {
                return
            }
            state.endReadLastRecord = lastRecord
            state.endReadPatchEnd = patchEnd
            state.endReadAwaitsRecord = false
        }
    }

    func noteEndAwaitsRecord(patchEnd: Date?) {
        transition { state in
            guard type == .tempBasal, state.isFinished, !state.isFinalized, !state.endedOpen else {
                return
            }
            state.endReadLastRecord = nil
            state.endReadPatchEnd = patchEnd
            state.endReadAwaitsRecord = true
        }
    }

    @discardableResult func raiseAfterEnd(to delivered: Double) -> Bool {
        transition { state -> Bool in
            state.raiseAfterEnd(to: delivered)
        }
    }

    @discardableResult func confirmAfterEnd(delivered: Double) -> Bool {
        transition { state -> Bool in
            guard state.isFinished, !state.isFinalized else {
                return false
            }
            let raised = state.raiseAfterEnd(to: delivered)
            let confirmed = state.confirmation != .confirmed
            state.confirmation = .confirmed
            return raised || confirmed
        }
    }

    @discardableResult func finalize(deliveredUnits delivered: Double?, endDate: Date? = nil, at now: Date = Date.now) -> Bool {
        transition { state -> Bool in
            guard !state.isFinalized else {
                return false
            }
            let entry = closingEntry(of: state, deliveredUnits: delivered ?? fallbackAmount(of: state), endDate: endDate, now: now)
            state.finalDeliveredUnits = entry.deliveredUnits
            state.finalEndDate = entry.endDate
            state.finalizedAt = now
            state.recordedParts = []
            return true
        }
    }

    // MARK: - Reports

    public func toDoseEntry(isMutable: Bool = false, endDate: Date = Date.now) -> DoseEntry {
        doseEntry(of: snapshot, isMutable: isMutable, endDate: endDate)
    }

    func doseEntry(of state: State, isMutable: Bool = false, endDate: Date = Date.now) -> DoseEntry {
        switch type {
        case .bolus:
            guard state.isFinished else {
                return bolusDoseEntry(
                    isMutable: isMutable,
                    endDate: isMutable ? estimatedEndDate : endDate,
                    deliveredUnits: isMutable ? nil : state.deliveredUnits
                )
            }

            let delivered: Double? = isMutable && countsInFull(state) ? nil : state.deliveredUnits
            return bolusDoseEntry(
                isMutable: isMutable,
                endDate: bolusEnd(of: state, delivered: delivered ?? value),
                deliveredUnits: delivered
            )

        case .basal:
            return DoseEntry(
                type: .basal,
                startDate: startDate,
                value: roundBasalRate(value),
                unit: .unitsPerHour,
                decisionId: decisionId,
                insulinType: insulinType
            )

        case .tempBasal:
            let actualEndDate: Date
            if state.isFinished {
                actualEndDate = tempBasalEnd(of: state)
            } else if isMutable {
                actualEndDate = estimatedEndDate
            } else {
                actualEndDate = min(endDate, estimatedEndDate)
            }

            return tempBasalDoseEntry(
                isMutable: isMutable,
                endDate: actualEndDate,
                deliveredUnits: isMutable ? nil : estimatedTempBasalDelivery(until: actualEndDate)
            )

        case .suspend:
            return DoseEntry(
                suspendDate: startDate,
                automatic: automatic
            )

        case .resume:
            return DoseEntry(
                resumeDate: startDate,
                insulinType: insulinType,
                automatic: automatic
            )
        }
    }

    private func closingEntry(of state: State, deliveredUnits delivered: Double, endDate: Date?, now: Date) -> DoseEntry {
        switch type {
        case .bolus:
            return bolusDoseEntry(isMutable: false, endDate: bolusEnd(of: state, delivered: delivered, now: now), deliveredUnits: delivered)

        case .tempBasal:
            let end = endDate.map { min(max($0, startDate), estimatedEndDate) } ?? tempBasalEnd(of: state, now: now)
            return tempBasalDoseEntry(isMutable: false, endDate: end, deliveredUnits: delivered)

        case .basal,
             .resume,
             .suspend:
            return doseEntry(of: state)
        }
    }

    private func fixedFinalEntry(of state: State) -> DoseEntry? {
        guard let finalEndDate = state.finalEndDate else {
            return nil
        }

        switch type {
        case .bolus:
            return bolusDoseEntry(isMutable: false, endDate: finalEndDate, deliveredUnits: state.finalDeliveredUnits)
        case .tempBasal:
            return tempBasalDoseEntry(isMutable: false, endDate: finalEndDate, deliveredUnits: state.finalDeliveredUnits)
        case .basal,
             .resume,
             .suspend:
            return nil
        }
    }

    var finalEvent: NewPumpEvent? {
        fixedFinalEvent(of: snapshot)
    }

    func fixedFinalEvent(of state: State) -> NewPumpEvent? {
        fixedFinalEntry(of: state).flatMap { NewPumpEvent.finishedDose(self, entry: $0) }
    }

    var fallbackDeliveredUnits: Double {
        fallbackAmount(of: snapshot)
    }

    func fallbackAmount(of state: State) -> Double {
        switch type {
        case .bolus:
            return countsInFull(state) ? value : state.deliveredUnits

        case .tempBasal:
            return tempBasalEstimate(of: state, restarted: false).units

        case .basal,
             .resume,
             .suspend:
            return 0
        }
    }

    public enum TempBasalEstimateSource: String {
        /// The amount the last status of its segment showed, and its rate since
        case status
        case rateTimesDuration = "rate × duration"
    }

    func tempBasalEstimate(of state: State, restarted: Bool, until: Date? = nil) -> (units: Double, source: TempBasalEstimateSource) {
        let end = until.map { max(min($0, tempBasalEnd(of: state)), startDate) } ?? tempBasalEnd(of: state)
        let rateTimesDuration = estimatedTempBasalDelivery(until: end)

        guard !restarted, !state.recordMatchDisabled, let delivered = state.statusDelivery,
              let receivedAt = state.statusDeliveryReceivedAt
        else {
            return (rateTimesDuration, .rateTimesDuration)
        }

        let since = value * max(0, end.timeIntervalSince(receivedAt)) / .hours(1)
        let estimate = max(delivered, min(delivered + since, value * max(0, end.timeIntervalSince(startDate)) / .hours(1)))
        return (((estimate / 0.05).rounded() * 0.05).rounded(toPlaces: 2), .status)
    }

    func countsInFull(_ state: State) -> Bool {
        guard type == .bolus else {
            return false
        }

        switch state.finishReason {
        case .completionNotSeen:
            return true
        case .cancelled,
             .interrupted:
            return state.confirmation != .confirmed
        case .completed,
             .none:
            return false
        }
    }

    func deliveryDeadline(of state: State) -> Date {
        Self.deliveryDeadline(of: value, sentAt: state.sentAt ?? startDate)
    }

    static func deliveryDeadline(of units: Double, sentAt: Date) -> Date {
        sentAt.addingTimeInterval(.minutes(units / deadlineBolusUnitsPerMinute) + deliveryGrace)
    }

    private func bolusEnd(of state: State, delivered: Double, now: Date = Date.now) -> Date {
        if let observedEndDate = state.observedEndDate {
            return observedEndDate
        }

        let latest = state.finishedAt ?? now
        let from = state.lastProgressAt ?? startDate
        let remaining = max(0, delivered - (state.lastProgressUnits ?? 0))
        let end = from.addingTimeInterval(.minutes(remaining / Self.observedBolusUnitsPerMinute))

        return max(min(end, latest), startDate)
    }

    func tempBasalEnd(of state: State, now: Date = Date.now) -> Date {
        let ended = state.observedEndDate ?? state.finishedAt ?? now
        return max(min(ended, estimatedEndDate), startDate)
    }

    private func estimatedTempBasalDelivery(until endDate: Date) -> Double {
        let units = value * (max(0, endDate.timeIntervalSince(startDate)) / .hours(1))
        return ((units / 0.05).rounded() * 0.05).rounded(toPlaces: 2)
    }

    private func bolusDoseEntry(isMutable: Bool, endDate: Date, deliveredUnits: Double?) -> DoseEntry {
        DoseEntry(
            type: .bolus,
            startDate: startDate,
            endDate: endDate,
            value: value.rounded(toPlaces: 2),
            unit: .units,
            decisionId: decisionId,
            deliveredUnits: deliveredUnits?.rounded(toPlaces: 2),
            insulinType: insulinType,
            automatic: automatic,
            isMutable: isMutable
        )
    }

    private func tempBasalDoseEntry(isMutable: Bool, endDate: Date, deliveredUnits: Double?) -> DoseEntry {
        DoseEntry(
            type: .tempBasal,
            startDate: startDate,
            endDate: endDate,
            value: value,
            unit: .unitsPerHour,
            decisionId: decisionId,
            deliveredUnits: deliveredUnits?.rounded(toPlaces: 2),
            insulinType: insulinType,
            automatic: automatic,
            isMutable: isMutable
        )
    }

    private func roundBasalRate(_ rate: Double) -> Double {
        UnfinalizedDose.roundBasalRate(rate)
    }

    static func roundBasalRate(_ rate: Double) -> Double {
        MedtrumPumpManager.onboardingSupportedBasalRates.last(where: { $0 <= rate + MedtrumPumpManager.stepNoise }) ?? 0
    }

    public static func defaultBasalDose(basalSchedule: BasalSchedule, insulineType: InsulinType?) -> UnfinalizedDose {
        let now = Date()
        let startOfDay = Calendar.current.startOfDay(for: now)
        let nowTimeInterval = now.timeIntervalSince(startOfDay)

        let currentRate = basalSchedule.entries.last(where: { $0.startTime <= nowTimeInterval })?.rate ?? 0
        return UnfinalizedDose(
            basalRate: currentRate,
            insulinType: insulineType,
            startDate: Date.now
        )
    }
}
