import CoreBluetooth
import LoopKit

public enum BasalState: Int {
    case active = 0
    case suspended = 1
    case tempBasal = 2
}

public enum BolusState: Int {
    case noBolus = 0
    case inProgress = 1
    case canceling = 2
}

public enum ExpiryMode: Int {
    case `default` = 1
    case extended = 2

    var lifespan: TimeInterval {
        switch self {
        case .default:
            return .hours(72)
        case .extended:
            return .hours(112)
        }
    }

    var gracePeriod: TimeInterval {
        .hours(8)
    }

    var timer: UInt8 {
        self == .default ? 1 : 0
    }
}

public struct PreviousPatch: Codable {
    public var patchId: Data
    public var lastStateRaw: UInt8
    public var lastSyncAt: Date
    public var battery: Double
    public var activatedAt: Date
    public var deactivatedAt: Date
    public var initialReservoirLevel: Double?
    public var reservoirLevel: Double?
}

public class MedtrumPumpState: RawRepresentable {
    public typealias RawValue = PumpManager.RawStateValue

    public required init(rawValue: RawValue) {
        isOnboarded = rawValue["isOnboarded"] as? Bool ?? false
        lastSync = rawValue["lastSync"] as? Date ?? Date.distantPast
        pumpSN = rawValue["pumpSN"] as? Data ?? Data()
        useSilentTones = rawValue["useSilentTones"] as? Bool ?? false
        lowReservoirWarning = rawValue["lowReservoirWarning"] as? Double
        sessionToken = rawValue["sessionToken"] as? Data ?? Data()
        backupSessionToken = rawValue["backupSessionToken"] as? Data ?? Data()
        patchId = rawValue["patchId"] as? Data ?? Data()
        peripheralIdentifier = (rawValue["peripheralIdentifier"] as? String).flatMap { UUID(uuidString: $0) }
        currentSequenceNumber = rawValue["currentSequenceNumber"] as? Int ?? 0
        syncedSequenceNumber = rawValue["syncedSequenceNumber"] as? Int ?? 0
        sequenceConfirmedAt = rawValue["sequenceConfirmedAt"] as? Date
        skippedRecordSequences = rawValue["skippedRecordSequences"] as? [Int] ?? []
        answeredBolusRecords = rawValue["answeredBolusRecords"] as? [Int] ??
            (rawValue["answeredBolusRecords"] as? [[String: Any]] ?? []).compactMap { $0["sequence"] as? Int }
        sessionStartSequence = rawValue["sessionStartSequence"] as? Int
        unmatchedBolusRecords = rawValue["unmatchedBolusRecords"] as? [Int] ?? []
        bolusesFinalWithoutRecord = (rawValue["bolusesFinalWithoutRecord"] as? [BolusFinalWithoutRecord.RawValue] ?? [])
            .compactMap(BolusFinalWithoutRecord.init(rawValue:))
        possibleBolusRecords = (rawValue["possibleBolusRecords"] as? [PossibleBolusRecord.RawValue] ?? [])
            .compactMap(PossibleBolusRecord.init(rawValue:))
        releasedBolusBacklogRecord = (rawValue["releasedBolusBacklogRecord"] as? PossibleBolusRecord.RawValue)
            .flatMap(PossibleBolusRecord.init(rawValue:))
        patchActivatedAt = rawValue["patchActivatedAt"] as? Date ?? nil
        deviceType = rawValue["deviceType"] as? UInt8 ?? 0
        swVersion = rawValue["swVersion"] as? String ?? "0.0.0"
        pumpTime = rawValue["pumpTime"] as? Date ?? Date()
        pumpTimeSyncedAt = rawValue["pumpTimeSyncedAt"] as? Date ?? Date()
        patchUTCOffset = rawValue["patchUTCOffset"] as? TimeInterval
        maxHourlyInsulin = rawValue["maxHourlyInsulin"] as? Double ?? 20
        maxDailyInsulin = rawValue["maxDailyInsulin"] as? Double ?? 100
        initialReservoir = rawValue["initialReservoir"] as? Double
        reservoir = rawValue["reservoir"] as? Double ?? 0
        battery = rawValue["battery"] as? Double ?? 0
        notificationAfterActivation = rawValue["notificationAfterActivation"] as? TimeInterval ?? .hours(72)

        if let expiryModeRaw = rawValue["expiryMode"] as? ExpiryMode.RawValue {
            expiryMode = ExpiryMode(rawValue: expiryModeRaw) ?? .default
        } else if let expirationTimer = rawValue["expirationTimer"] as? UInt8 {
            expiryMode = expirationTimer == 1 ? .default : .extended
        } else {
            expiryMode = .default
        }

        if let previousPatchRaw = rawValue["previousPatch"] as? Data {
            do {
                previousPatch = try JSONDecoder().decode(PreviousPatch.self, from: previousPatchRaw)
            } catch {}
        }

        if let rawInsulinType = rawValue["insulinType"] as? InsulinType.RawValue {
            insulinType = InsulinType(rawValue: rawInsulinType)
        }

        if let pumpStateRaw = rawValue["pumpState"] as? PatchState.RawValue {
            pumpState = PatchState(rawValue: pumpStateRaw) ?? .none
        } else {
            pumpState = .none
        }
        lastShownNotDeliveringAt = rawValue["lastShownNotDeliveringAt"] as? Date

        patchSessionEnded = rawValue["patchSessionEnded"] as? Bool ?? pumpState.isSetup
        activationSentAt = rawValue["activationSentAt"] as? Date

        if let rawBasalSchedule = rawValue["basalSchedule"] as? BasalSchedule.RawValue {
            basalSchedule = BasalSchedule(rawValue: rawBasalSchedule) ??
                BasalSchedule(entries: [LoopKit.RepeatingScheduleValue(startTime: 0, value: 0)])
        } else {
            basalSchedule = BasalSchedule(entries: [LoopKit.RepeatingScheduleValue(startTime: 0, value: 0)])
        }

        if let basalStateRaw = rawValue["basalState"] as? BasalState.RawValue {
            basalState = BasalState(rawValue: basalStateRaw) ?? .active
        } else {
            basalState = .active
        }

        if let alarmSettingRaw = rawValue["alarmSetting"] as? AlarmSettings.RawValue {
            alarmSetting = AlarmSettings(rawValue: alarmSettingRaw) ?? .BeepOnly
        } else {
            alarmSetting = .BeepOnly
        }

        pendingBolus = (rawValue["pendingBolus"] as? PendingBolus.RawValue).flatMap(PendingBolus.init(rawValue:))
        pendingTempBasal = (rawValue["pendingTempBasal"] as? PendingTempBasal.RawValue).flatMap(PendingTempBasal.init(rawValue:))
        let readAt = Date.now
        heldBasalDoses = (rawValue["heldBasalDoses"] as? [UnfinalizedDose.RawValue] ?? []).compactMap {
            HeldBasalDose(rawValue: $0, readAt: readAt)
        }

        if let rawDoseEntry = rawValue["bolusDose"] as? UnfinalizedDose.RawValue {
            bolusDose = UnfinalizedDose(rawValue: rawDoseEntry)
        } else {
            bolusDose = nil
        }

        loopWatermark = rawValue["loopWatermark"] as? Date
        if let rawDoseEntry = rawValue["basalDose"] as? UnfinalizedDose.RawValue, let decoded = UnfinalizedDose(rawValue: rawDoseEntry) {
            basalDose = decoded
            basalDoseIsPlaceholder = rawValue["basalDoseIsPlaceholder"] as? Bool ?? false
        } else {
            basalDose = UnfinalizedDose.defaultBasalDose(basalSchedule: basalSchedule, insulineType: insulinType)
            basalDoseIsPlaceholder = true
        }

        unconfirmedTempBasal = (rawValue["unconfirmedTempBasal"] as? UnfinalizedDose.RawValue).flatMap(UnfinalizedDose.init(rawValue:))
        var awaitingRecord = Self.deduplicated(
            (rawValue["awaitingRecord"] as? [UnfinalizedDose.RawValue] ?? []).compactMap(UnfinalizedDose.init(rawValue:))
        )

        func isWaiting(_ dose: UnfinalizedDose) -> Bool {
            if awaitingRecord.contains(where: { $0.isSameDose(as: dose) }) {
                return true
            }
            guard dose.isFinished else {
                return false
            }
            awaitingRecord.append(dose)
            return true
        }
        if let running = bolusDose, isWaiting(running) {
            bolusDose = nil
        }
        if isWaiting(basalDose) {
            basalDose = UnfinalizedDose.defaultBasalDose(basalSchedule: basalSchedule, insulineType: insulinType)
            basalDoseIsPlaceholder = true
        }

        awaitingRecordStorage = Locked(awaitingRecord)
        uncertainDeliveriesStorage = Locked(
            (rawValue["uncertainDeliveries"] as? [UncertainDelivery.RawValue] ?? []).compactMap(UncertainDelivery.init(rawValue:))
        )
        settleOrphanedUncertainDeliveries(at: Date.now)
    }

    static func deduplicated(_ doses: [UnfinalizedDose]) -> [UnfinalizedDose] {
        var kept: [UnfinalizedDose] = []

        for dose in doses {
            guard let index = kept.firstIndex(where: { $0.isSameDose(as: dose) }) else {
                kept.append(dose)
                continue
            }

            if dose.isFinalized, !kept[index].isFinalized {
                kept[index] = dose
            }
        }

        return kept
    }

    public init(_ basal: BasalRateSchedule?) {
        isOnboarded = false
        lastSync = Date.distantPast
        pumpSN = Data()
        useSilentTones = false
        lowReservoirWarning = nil
        pendingBolus = nil
        pendingTempBasal = nil
        heldBasalDoses = []
        bolusDose = nil
        unconfirmedTempBasal = nil
        awaitingRecordStorage = Locked([])
        uncertainDeliveriesStorage = Locked([])
        sessionToken = Data()
        backupSessionToken = Data()
        patchId = Data()
        peripheralIdentifier = nil
        currentSequenceNumber = 0
        syncedSequenceNumber = 0
        sequenceConfirmedAt = nil
        skippedRecordSequences = []
        answeredBolusRecords = []
        sessionStartSequence = 0
        unmatchedBolusRecords = []
        bolusesFinalWithoutRecord = []
        possibleBolusRecords = []
        releasedBolusBacklogRecord = nil
        patchActivatedAt = nil
        deviceType = 0
        swVersion = "0.0.0"
        pumpTime = Date()
        pumpTimeSyncedAt = Date()
        patchUTCOffset = nil
        pumpState = .none
        lastShownNotDeliveringAt = nil
        patchSessionEnded = true
        activationSentAt = nil

        maxHourlyInsulin = 20
        maxDailyInsulin = 100
        reservoir = 0
        battery = 0
        basalState = .active
        alarmSetting = .BeepOnly
        expiryMode = .default
        notificationAfterActivation = .hours(72)
        previousPatch = nil

        if let basal = basal {
            basalSchedule = BasalSchedule(entries: basal.items)
        } else {
            basalSchedule = BasalSchedule(entries: [LoopKit.RepeatingScheduleValue(startTime: 0, value: 0)])
        }

        basalDose = UnfinalizedDose.defaultBasalDose(basalSchedule: basalSchedule, insulineType: insulinType)
        basalDoseIsPlaceholder = true
    }

    public var rawValue: RawValue {
        var value: [String: Any] = [:]

        value["isOnboarded"] = isOnboarded
        value["lastSync"] = lastSync
        value["insulinType"] = insulinType?.rawValue
        value["lowReservoirWarning"] = lowReservoirWarning
        value["pumpSN"] = pumpSN
        value["sessionToken"] = sessionToken
        value["backupSessionToken"] = backupSessionToken
        value["patchId"] = patchId
        value["peripheralIdentifier"] = peripheralIdentifier?.uuidString
        value["currentSequenceNumber"] = currentSequenceNumber
        value["syncedSequenceNumber"] = syncedSequenceNumber
        value["sequenceConfirmedAt"] = sequenceConfirmedAt
        if !skippedRecordSequences.isEmpty {
            value["skippedRecordSequences"] = skippedRecordSequences
        }
        if !answeredBolusRecords.isEmpty {
            value["answeredBolusRecords"] = answeredBolusRecords
        }
        value["sessionStartSequence"] = sessionStartSequence
        if !unmatchedBolusRecords.isEmpty {
            value["unmatchedBolusRecords"] = unmatchedBolusRecords
        }
        if !bolusesFinalWithoutRecord.isEmpty {
            value["bolusesFinalWithoutRecord"] = bolusesFinalWithoutRecord.map(\.rawValue)
        }
        if !possibleBolusRecords.isEmpty {
            value["possibleBolusRecords"] = possibleBolusRecords.map(\.rawValue)
        }
        value["releasedBolusBacklogRecord"] = releasedBolusBacklogRecord?.rawValue
        value["patchActivatedAt"] = patchActivatedAt
        value["patchGracePeriodFrom"] = patchGracePeriodFrom
        value["patchExpiresAt"] = patchExpiresAt
        value["deviceType"] = deviceType
        value["swVersion"] = swVersion
        value["pumpTime"] = pumpTime
        value["pumpTimeSyncedAt"] = pumpTimeSyncedAt
        value["patchUTCOffset"] = patchUTCOffset
        value["pumpState"] = pumpState.rawValue
        value["lastShownNotDeliveringAt"] = lastShownNotDeliveringAt
        value["patchSessionEnded"] = patchSessionEnded
        value["activationSentAt"] = activationSentAt
        value["maxHourlyInsulin"] = maxHourlyInsulin
        value["maxDailyInsulin"] = maxDailyInsulin
        value["basalSchedule"] = basalSchedule.rawValue
        value["initialReservoir"] = initialReservoir
        value["pendingBolus"] = pendingBolus?.rawValue
        value["pendingTempBasal"] = pendingTempBasal?.rawValue
        value["bolusDose"] = bolusDose?.rawValue
        value["basalDose"] = basalDose.rawValue
        value["loopWatermark"] = loopWatermark
        if basalDoseIsPlaceholder {
            value["basalDoseIsPlaceholder"] = true
        }
        if !heldBasalDoses.isEmpty {
            value["heldBasalDoses"] = heldBasalDoses.map(\.rawValue)
        }
        value["unconfirmedTempBasal"] = unconfirmedTempBasal?.rawValue
        value["awaitingRecord"] = awaitingRecord.map(\.rawValue)
        value["uncertainDeliveries"] = uncertainDeliveries.map(\.rawValue)
        value["reservoir"] = reservoir
        value["battery"] = battery
        value["basalState"] = basalState.rawValue
        value["alarmSetting"] = alarmSetting.rawValue
        value["expiryMode"] = expiryMode.rawValue
        value["notificationAfterActivation"] = notificationAfterActivation
        value["useSilentTones"] = useSilentTones

        if let previousPatch = previousPatch {
            do {
                value["previousPatch"] = try JSONEncoder().encode(previousPatch)
            } catch {}
        }

        return value
    }

    public var isOnboarded: Bool
    public var insulinType: InsulinType?
    public var lastSync: Date
    public var pumpSN: Data {
        didSet {
            guard pumpSN != oldValue else {
                return
            }

            peripheralIdentifier = nil
        }
    }

    public var lowReservoirWarning: Double?
    public var useSilentTones: Bool

    public var sessionToken: Data
    public var backupSessionToken: Data
    public var patchId: Data

    public var peripheralIdentifier: UUID?

    public var currentSequenceNumber: Int
    public var syncedSequenceNumber: Int
    public var sequenceConfirmedAt: Date?
    public var sequenceConfirmedInThisRun: (at: Date, uptime: TimeInterval)?
    public var skippedRecordSequences: [Int]
    public var answeredBolusRecords: [Int]
    public var sessionStartSequence: Int?
    public var unmatchedBolusRecords: [Int]
    public var bolusesFinalWithoutRecord: [BolusFinalWithoutRecord]
    public var possibleBolusRecords: [PossibleBolusRecord]
    public var releasedBolusBacklogRecord: PossibleBolusRecord?

    var recordNumbersPatchId: Int? {
        patchId.isEmpty ? nil : Int(patchId.toUInt64() & 0xFFFF)
    }

    func resetRecordSequence() {
        currentSequenceNumber = 0
        syncedSequenceNumber = 0
        sequenceConfirmedAt = nil
        sequenceConfirmedInThisRun = nil
        skippedRecordSequences = []
        answeredBolusRecords = []
        sessionStartSequence = 0
        unmatchedBolusRecords = []
        bolusesFinalWithoutRecord = []
        possibleBolusRecords = []
        releasedBolusBacklogRecord = nil
    }

    public var patchActivatedAt: Date?
    public var patchGracePeriodFrom: Date? {
        guard let activatedAt = patchActivatedAt else {
            return nil
        }

        return activatedAt.addingTimeInterval(expiryMode.lifespan)
    }

    public var patchExpiresAt: Date? {
        guard let activatedAt = patchActivatedAt else {
            return nil
        }

        return activatedAt.addingTimeInterval(expiryMode.lifespan + expiryMode.gracePeriod)
    }

    public var previousPatch: PreviousPatch?

    public var deviceType: UInt8
    public var swVersion: String

    public var pumpTime: Date
    public var pumpTimeSyncedAt: Date

    var patchClockSkew: TimeInterval {
        pumpTime.timeIntervalSince(pumpTimeSyncedAt)
    }

    public var patchUTCOffset: TimeInterval?

    public var pumpState: PatchState
    public var lastShownNotDeliveringAt: Date?
    public var patchSessionEnded: Bool
    public var activationSentAt: Date?
    public var initialReservoir: Double?
    public var reservoir: Double
    public var battery: Double

    public var maxHourlyInsulin: Double
    public var maxDailyInsulin: Double
    public var alarmSetting: AlarmSettings
    public var expiryMode: ExpiryMode
    public var notificationAfterActivation: TimeInterval

    struct BolusCancel {
        let id = UUID()
        let since: Date
        let dose: UnfinalizedDose?
        let pendingSentAt: Date?
    }

    private let bolusCancels = Locked<[BolusCancel]>([])

    /// A cancel's longest run: a connect - joining one past didConnect, its session watchdog 150 s
    /// (`BluetoothManager`), the steps before it 15 s each - the wait for the command lock (`commandActivityTimeout`,
    /// 3 min) and the write (`PeripheralManager.writeTimeout`, 30 s): some 6 min, rounded up. Only a backstop for one
    /// orphaned: its bolus over, a cancel shows `.canceling` no longer anyway, and one of none known never does.
    static let cancelBolusBackstop: TimeInterval = .minutes(7)

    weak var doseLock: NSRecursiveLock?

    public var primeProgress: UInt8 = 0
    public var isConnected: Bool = false
    public var cancelingBolusSince: Date? {
        let cancels = bolusCancels.value
        guard !cancels.isEmpty else {
            return nil
        }
        let now = Date.now
        let since = { cancels.filter { self.isShowing($0, at: now) }.map(\.since).min() }
        return doseLock.map { $0.withLock(since) } ?? since()
    }
    public var bluetoothState: CBManagerState = .unknown
    var lastSegmentStart: Date?

    public var bolusDose: UnfinalizedDose?

    public var pendingBolus: PendingBolus?

    public var pendingTempBasal: PendingTempBasal?

    public var heldBasalDoses: [HeldBasalDose]

    public var unconfirmedTempBasal: UnfinalizedDose?

    public var awaitingRecord: [UnfinalizedDose] {
        awaitingRecordStorage.value
    }

    func mutateAwaitingRecord(_ changes: (inout [UnfinalizedDose]) -> Void) {
        awaitingRecordStorage.mutate(changes)
    }

    private let awaitingRecordStorage: Locked<[UnfinalizedDose]>

    public var uncertainDeliveries: [UncertainDelivery] {
        UncertainDelivery.kept(uncertainDeliveriesStorage.value, at: wallClock())
    }

    func mutateUncertainDeliveries(_ changes: (inout [UncertainDelivery]) -> Void) {
        uncertainDeliveriesStorage.mutate(changes)
    }

    private let uncertainDeliveriesStorage: Locked<[UncertainDelivery]>

    private var trackedDoses: [UnfinalizedDose] {
        [bolusDose, basalDose, unconfirmedTempBasal].compactMap { $0 } + awaitingRecord
    }

    func settleOrphanedUncertainDeliveries(at now: Date) {
        let doses = trackedDoses.map { (key: UncertainDelivery.DoseKey($0), final: $0.snapshot) }
        mutateUncertainDeliveries { deliveries in
            for index in deliveries.indices where !deliveries[index].isSettled {
                let dose = doses.first { deliveries[index].isOf($0.key) }
                if let dose, !dose.final.isFinalized {
                    continue
                }
                deliveries[index].outcome = dose == nil ? .untracked : .final
                deliveries[index].delivered = dose?.final.finalDeliveredUnits
                deliveries[index].settledAt = now
            }
        }
    }

    public func phase(of delivery: UncertainDelivery) -> UncertainDelivery.Phase {
        if let outcome = delivery.outcome {
            return .settled(outcome)
        }

        switch delivery.kind {
        case .bolus:
            guard let dose = trackedDoses.first(where: delivery.isOf) else {
                return .countedInFull
            }
            let ended = dose.snapshot
            guard ended.isFinished, !dose.countsInFull(ended) else {
                return .countedInFull
            }
            return .countedAs(ended.deliveredUnits)
        case .tempBasal:
            return unconfirmedTempBasal.map(delivery.isOf) == true ? .notReported : .awaitingRecord
        case .tempBasalCancel:
            let running = basalDose.snapshot
            guard delivery.isOf(basalDose), !running.isFinished else {
                return .awaitingRecord
            }
            return running.stopUnansweredAt != nil ? .countedRunning : .stillRunning
        }
    }

    var stoppedWithNoSession: Bool {
        patchSessionEnded && pumpState.isTerminated
    }

    public var isActivatedWithNoSession: Bool {
        patchSessionEnded && pumpState.isRunning
    }

    public var deliveryIsUncertain: Bool {
        if let bolus = bolusDose?.snapshot, bolus.confirmation == .uncertain, !bolus.isFinished {
            return true
        }

        if unconfirmedTempBasal != nil {
            return true
        }

        let basal = basalDose
        let running = basal.snapshot
        return basal.type == .tempBasal && running.stopUnansweredAt != nil && !running.isFinished &&
            Date.now < basal.estimatedEndDate
    }

    private var isCancelingBolus: Bool {
        cancelingBolusSince != nil
    }

    func beginBolusCancel(at date: Date = Date.now) -> BolusCancel {
        let cancel: BolusCancel
        if let running = bolusDose, !running.isFinished {
            cancel = BolusCancel(since: date, dose: running, pendingSentAt: nil)
        } else {
            cancel = BolusCancel(since: date, dose: nil, pendingSentAt: pendingBolus?.sentAt)
        }
        bolusCancels.mutate { $0.append(cancel) }
        return cancel
    }

    func endBolusCancel(_ cancel: BolusCancel) {
        bolusCancels.mutate { $0.removeAll { $0.id == cancel.id } }
    }

    func isOfTheRunningBolus(_ cancel: BolusCancel) -> Bool {
        let running = bolusDose.flatMap { $0.isFinished ? nil : $0 }
        if let dose = cancel.dose {
            return running === dose
        }
        if let sentAt = cancel.pendingSentAt {
            return running?.sentAt == sentAt || (running == nil && pendingBolus?.sentAt == sentAt)
        }
        return running == nil && pendingBolus == nil
    }

    private func isShowing(_ cancel: BolusCancel, at now: Date) -> Bool {
        (cancel.dose != nil || cancel.pendingSentAt != nil) &&
            now.timeIntervalSince(cancel.since) < Self.cancelBolusBackstop && isOfTheRunningBolus(cancel)
    }

    public var bolusState: BolusState {
        if isCancelingBolus {
            return .canceling
        }

        return bolusDose == nil ? .noBolus : .inProgress
    }

    public var basalState: BasalState
    public var basalDose: UnfinalizedDose {
        didSet {
            basalDoseSince = monotonicClock()
            basalDoseIsPlaceholder = false
        }
    }

    public internal(set) var basalDoseIsPlaceholder = false

    public internal(set) var loopWatermark: Date?

    var basalDoseSince: TimeInterval?
    var monotonicClock: () -> TimeInterval = { .continuousUptime }
    var wallClock: () -> Date = { Date.now }
    public var basalSchedule: BasalSchedule

    public var basalDeliveryState: PumpManagerStatus.BasalDeliveryState {
        if pumpState.rawValue >= PatchState.occlusion.rawValue {
            return .pumpInoperable
        }

        switch basalDose.type {
        case .basal,
             .bolus,
             .resume:
            return .active(basalDose.startDate)
        case .suspend:
            return .suspended(basalDose.startDate)
        case .tempBasal:
            let dose = basalDose
            let tempBasal = dose.snapshot
            guard !tempBasal.isFinished else {
                return .active(dose.tempBasalEnd(of: tempBasal))
            }
            return .tempBasal(dose.doseEntry(of: tempBasal, isMutable: true))
        }
    }

    var bolusDeliveryState: PumpManagerStatus.BolusState {
        if isCancelingBolus {
            return .canceling
        }

        guard let dose = bolusDose?.toDoseEntry(isMutable: true) else {
            return .noBolus
        }

        return .inProgress(dose)
    }

    public var currentBaseBasalRate: Double {
        let now = Date()
        let startOfDay = Calendar.current.startOfDay(for: now)
        let nowTimeInterval = now.timeIntervalSince(startOfDay)

        return basalSchedule.entries.last(where: { $0.startTime <= nowTimeInterval })?.rate ?? 0
    }

    public var model: String {
        let type = Crypto.simpleDecrypt(Data(pumpSN.reversed())).toUInt64()

        if (126_000_000 ..< 126_999_999).contains(type) {
            return "MD0201"
        } else if (127_000_000 ..< 127_999_999).contains(type) {
            return "MD5201"
        } else if (128_000_000 ..< 128_999_999).contains(type) {
            return "MD8201"
        } else if (130_000_000 ..< 130_999_999).contains(type) {
            return "MD0202"
        } else if (131_000_000 ..< 131_999_999).contains(type) {
            return "MD5202"
        } else if (148_000_000 ..< 148_999_999).contains(type) {
            return "MD8301"
        } else {
            return "INVALID"
        }
    }

    public var pumpName: String {
        let model = self.model
        if model == "MD8301" {
            return "Medtrum Nano 300U"
        } else if model == "INVALID" {
            return "Medtrum Nano UNKNOWN"
        } else {
            return "Medtrum Nano 200U"
        }
    }

    func shouldShowTimeWarning() -> Bool {
        abs(pumpTimeSyncedAt.timeIntervalSince1970 - pumpTime.timeIntervalSince1970) > 15
    }

    public var debugDescription: String {
        [
            "## MedtrumPumpState - \(Date.now)",
            "* isOnboarded: \(isOnboarded)",
            "* lastSync: \(lastSync)",
            "* pumpState: \(pumpState.rawValue)",
            "* patchSessionEnded: \(patchSessionEnded)",
            "* activationSentAt: \(activationSentAt.map { "\($0)" } ?? "-")",
            "* pumpSN: \(pumpSN.hexEncodedString())",
            "* pumpName: \(pumpName)",
            "* model: \(model)",
            "* swVersion: \(swVersion)",
            "* maxDailyInsulin: \(maxDailyInsulin)u",
            "* maxHourlyInsulin: \(maxHourlyInsulin)u",
            "* battery: \(battery)",
            "* pumpTime: \(pumpTime)",
            "* pumpTimeSyncedAt: \(pumpTimeSyncedAt)",
            "* insulinType: \(String(describing: insulinType))",
            "* reservoirLevel: \(reservoir)",
            "* lowReservoirWarning: \(String(describing: lowReservoirWarning))",
            "* bolusState: \(bolusState.rawValue)",
            "* bluetoothState: \(bluetoothState.rawValue)",
            "* patchId: \(patchId.hexEncodedString())",
            "* recordSequence: \(syncedSequenceNumber)/\(currentSequenceNumber) (synced/pump)",
            "* awaitingRecord: \(awaitingRecord.map { "\($0.type.rawValue)@\($0.startDate)\($0.isFinalized ? " (final)" : "")" }.joined(separator: ", "))",
            "* unconfirmedTempBasal: \(unconfirmedTempBasal.map { "\($0.value) U/h sent \($0.sentAt.map { "\($0)" } ?? "-")" } ?? "-")",
            "* pendingTempBasal: \(pendingTempBasal.map { "\($0.unitsPerHour) U/h sent \($0.sentAt)" } ?? "-")",
            "* heldBasalDoses: \(heldBasalDoses.map { "\($0.dose.type.rawValue)@\($0.dose.startDate)" }.joined(separator: ", "))"
        ].joined(separator: "\n")
    }
}
