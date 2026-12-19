import CoreBluetooth
import HealthKit
import LoopKit
import UIKit

public class MedtrumPumpManager: DeviceManager {
    public let pluginIdentifier = "Medtrum"
    public let localizedTitle: String = "Medtrum Nano"

    public var inSignalLoss: Bool {
        Date.now.timeIntervalSince(state.lastSync) > .minutes(12)
    }

    public var isInoperable: Bool {
        state.basalDeliveryState == .pumpInoperable
    }

    public let managerIdentifier: String = "Medtrum"

    let log = MedtrumLogger(category: "MedtrumPumpManager")

    public let pumpDelegate = WeakSynchronizedDelegate<PumpManagerDelegate>()
    let statusObservers = WeakSynchronizedSet<PumpManagerStatusObserver>()
    let bolusProgressReporters = Locked(WeakSet<MedtrumDoseProgressReporter>())

    let doseReportLock = NSRecursiveLock()

    var finalizedIdentities: [Data: Date] = [:]
    static let finalizedIdentityRetention: TimeInterval = .hours(1)

    var pendingTempBasalEndStorage: TempBasalEnd?

    var tempBasalEndFromLastRun: (ending: TempBasalEnd, patchId: Data, restoredAt: Date)?

    var tempBasalEndAwaitingBolus: TempBasalEnd?

    var tempBasalCancelInFlight: UnfinalizedDose?
    var scheduleSetAsideForTheCancel: (basal: BasalData, receivedAt: Date, receivedUptime: TimeInterval)?

    var loopWatermarkModel = LoopWatermark()

    var openTempBasalEndReadAwaitsBolus = false

    /// How long after a temp basal ended back to back its records are read, at the earliest - see
    /// `readOpenTempBasalEndsSoon`: the loop's bolus, right behind the temp basal, has the link first. Only tests change it.
    var openTempBasalEndReadDelay: TimeInterval = 5

    /// How long a command waits for the host to take the state before it writes a bolus or a temp basal - see
    /// `handOverState`. Well past the 3 s a host can take as it saves (device 2026-10-23 21:43, a bolus of 2.05 U).
    /// Only tests change it.
    var dosingHandOverTimeout: TimeInterval = 10

    var earlyBolusCompletion: EarlyBolusCompletion?

    var bolusFromLastRun: UnfinalizedDose?

    var bolusStallWatch: BolusStallWatch?

    var bolusStallSilencedSentAt: Date?

    var unknownTempBasalSegments: Set<Date> = []

    var heldInFlight: [UnfinalizedDose] = []

    let tempBasalEndQueue = DispatchQueue(label: "com.nightscout.MedtrumKit.tempBasalEnd")

    let backgroundReadsStopped = Locked(false)

    var lastFinalsSentAt = Date.distantPast
    /// Without a batch for a while - no patch, or the host could not store the last one - the unconfirmed finals are
    /// sent on their own, this often at most
    static let unconfirmedFinalsResendInterval: TimeInterval = .minutes(1)
    /// A host that never confirms would have the finals pile up for good: one fixed this long ago is given up on
    static let unconfirmedFinalMaximumAge: TimeInterval = .hours(24)

    var heldForUnconfirmedRead: [UnfinalizedDose] = []

    let previousPatchsFullStatusAt = Locked(Date.distantPast)

    let statusesHandled = Locked(0)
    let haltsSeen = Locked(0)

    let activeCommands = Locked([UUID: Date]())
    let lastCommandEndedAt = Locked(Date.distantPast)
    let loopWaits = Locked([UUID: Date]())
    /// `ensureConnected` can orphan its completion; a command not finished this long after it connected no longer counts
    static let commandActivityTimeout: TimeInterval = .minutes(3)

    let commandLock = NSRecursiveLock()

    var now: () -> Date = { Date.now } {
        didSet {
            state.wallClock = now
        }
    }
    var uptime: () -> TimeInterval = { .continuousUptime } {
        didSet {
            state.monotonicClock = uptime
        }
    }

    public var state: MedtrumPumpState {
        didSet {
            state.doseLock = doseReportLock
            state.wallClock = now
        }
    }
    var oldState: MedtrumPumpState

    public let recordStore = PumpRecordStore()
    let recordHistory: PatchRecordHistory?
    public var rawState: PumpManager.RawStateValue {
        doseReportLock.withLock {
            if state.pendingBolus != nil || state.pendingTempBasal != nil {
                pendingDoseHandedOut = true
            }
            return state.rawValue
        }
    }

    var pendingDoseHandedOut = false

    private let logDeviceIdentifierLock = NSLock()
    private var logDeviceIdentifierStorage = ""

    var logDeviceIdentifier: String {
        logDeviceIdentifierLock.withLock { logDeviceIdentifierStorage }
    }

    func refreshLogDeviceIdentifier() {
        let identifier = state.pumpSN.hexEncodedString()
        logDeviceIdentifierLock.withLock { logDeviceIdentifierStorage = identifier }
    }

    var link: MedtrumLink!

    var bluetooth: BluetoothManager! {
        link as? BluetoothManager
    }

    init(state: MedtrumPumpState) {
        self.state = state
        state.doseLock = doseReportLock
        oldState = MedtrumPumpState(rawValue: state.rawValue)
        recordHistory = PatchRecordHistory()
        link = BluetoothManager(knownPeripheralIdentifier: state.peripheralIdentifier)
        refreshLogDeviceIdentifier()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appMovedToBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appMovedToForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )

        takeOverPendingBolus()
        takeOverPendingTempBasal()
        takeOverTempBasalEndFromLastRun()
        noteFinalsFromLastRun()
        link.pumpManager = self
        MedtrumLogger.pumpManager = self
    }

    init(state: MedtrumPumpState, link: MedtrumLink, recordHistory: PatchRecordHistory? = nil) {
        self.state = state
        state.doseLock = doseReportLock
        oldState = MedtrumPumpState(rawValue: state.rawValue)
        self.recordHistory = recordHistory
        self.link = link
        refreshLogDeviceIdentifier()

        takeOverPendingBolus()
        takeOverPendingTempBasal()
        takeOverTempBasalEndFromLastRun()
        noteFinalsFromLastRun()
        link.pumpManager = self
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        log.info("MedtrumPumpManager deallocated")
    }

    public func forgetBluetoothManager() {
        link?.pumpManager = nil
        link = nil
    }

    /// background sync, doesn't lock loops
    static let heartbeatSyncFreshnessInterval: TimeInterval = .minutes(2.5)

    /// start of the loop, try to avoid syncs
    static let loopSyncFreshnessInterval: TimeInterval = .minutes(4.5)

    /// background sync for a bolus past its deadline: sooner than the freshness interval, but not on every heartbeat -
    /// a full status may still show it delivering
    static let overdueBolusSyncInterval: TimeInterval = .minutes(1)

    static let patchTimeRefreshInterval: TimeInterval = .minutes(30)

    public required convenience init?(rawState: RawStateValue) {
        self.init(state: MedtrumPumpState(rawValue: rawState))
    }

    public var isOnboarded: Bool {
        state.isOnboarded
    }

    public static var onboardingMaximumBasalScheduleEntryCount: Int {
        48
    }

    public static var onboardingSupportedBasalRates: [Double] {
        // During onboard, we assume 300u -> 0.00-30U/hr
        // 0 U/hr is a supported scheduled basal rate
        (0 ... 600).map { Double($0) / 20 }
    }

    public static var onboardingSupportedBolusVolumes: [Double] {
        // 0.05 units for rates between 0.05-30U
        // 0 is not a supported bolus volume
        (1 ... 600).map { Double($0) / 20 }
    }

    public static var onboardingSupportedMaximumBolusVolumes: [Double] {
        MedtrumPumpManager.onboardingSupportedBolusVolumes
    }

    public var delegateQueue: DispatchQueue! {
        get {
            pumpDelegate.queue
        }
        set {
            pumpDelegate.queue = newValue
        }
    }

    public func roundToSupportedBolusVolume(units: Double) -> Double {
        supportedBolusVolumes.last(where: { $0 <= units + Self.stepNoise }) ?? 0
    }

    public func roundToSupportedBasalRate(unitsPerHour: Double) -> Double {
        supportedBasalRates.last(where: { $0 <= unitsPerHour + Self.stepNoise }) ?? 0
    }

    /// How far below a step a value may be and still be on it: floating point noise, far less than a step
    internal static let stepNoise = 1e-9

    public var supportedBasalRates: [Double] {
        guard !state.pumpSN.isEmpty else {
            return MedtrumPumpManager.onboardingSupportedBasalRates
        }

        // 300U -> 0.05-30U
        // 200U -> 0.05-25U
        return state.pumpName.contains("300U") ? MedtrumPumpManager.onboardingSupportedBasalRates : (0 ... 500)
            .map { Double($0) / 20 }
    }

    public var supportedBolusVolumes: [Double] {
        MedtrumPumpManager.onboardingSupportedBolusVolumes
    }

    public var supportedMaximumBolusVolumes: [Double] {
        MedtrumPumpManager.onboardingSupportedBolusVolumes
    }

    public var maximumBasalScheduleEntryCount: Int {
        MedtrumPumpManager.onboardingMaximumBasalScheduleEntryCount
    }

    public var minimumBasalScheduleEntryDuration: TimeInterval {
        TimeInterval(minutes: 30)
    }

    public var debugDescription: String {
        state.debugDescription
    }

    public func acknowledgeAlert(alertIdentifier _: LoopKit.Alert.AlertIdentifier) async throws {
    }

    public func getSoundBaseURL() -> URL? {
        nil
    }

    public func getSounds() -> [LoopKit.Alert.Sound] {
        []
    }

    public var pumpManagerDelegate: LoopKit.PumpManagerDelegate? {
        get {
            pumpDelegate.delegate
        }
        set {
            pumpDelegate.delegate = newValue
        }
    }

    private func device(_ state: MedtrumPumpState) -> HKDevice {
        HKDevice(
            name: state.pumpName,
            manufacturer: "Medtrum",
            model: state.model,
            hardwareVersion: nil,
            firmwareVersion: nil,
            softwareVersion: state.swVersion,
            localIdentifier: nil,
            udiDeviceIdentifier: nil
        )
    }

    var isDeactivatingPatch = false

    private var mustProvideBLEHeartbeat = false
    private var lastHeartbeat: Date = .distantPast

    private static let heartbeatInterval: TimeInterval = .minutes(1)

    func issueHeartbeatIfNeeded() {
        guard mustProvideBLEHeartbeat,
              Date.now.timeIntervalSince(lastHeartbeat) > Self.heartbeatInterval
        else {
            return
        }

        lastHeartbeat = Date.now
        log.info("Firing BLE heartbeat")

        pumpDelegate.notify { delegate in
            guard let delegate = delegate else {
                self.log.error("Heartbeat fire could not be reported -> Missing delegate")
                return
            }

            delegate.pumpManagerBLEHeartbeatDidFire(self)
        }
    }

    func handleStatus(_ syncResponse: SynchronizePacketResponse, duringReconnect: Bool, fullSync: Bool) {
        reportBolusFromLastRun()

        StateSyncer.sync(
            syncResponse: syncResponse,
            state: state,
            pumpManager: self,
            duringReconnect: duringReconnect,
            fullSync: fullSync
        )

        issueHeartbeatIfNeeded()
    }

    private let backgroundTask = BackgroundTask()
    @objc func appMovedToBackground() {
        recordHistory?.commit()
        if state.useSilentTones {
            log.info("Starting silent tones")
            backgroundTask.startBackgroundTask()
        }
    }

    @objc func appMovedToForeground() {
        backgroundTask.stopBackgroundTask()
    }
}

public extension MedtrumPumpManager {
    var pumpRecordsBasalProfileStartEvents: Bool {
        false
    }

    var pumpReservoirCapacity: Double {
        state.model == "MD8301" ? 300 : 200
    }

    var lastSync: Date? {
        state.lastSync
    }

    var status: PumpManagerStatus {
        self.status(state)
    }

    internal func status(_ state: MedtrumPumpState) -> PumpManagerStatus {
        PumpManagerStatus(
            timeZone: TimeZone.current,
            device: device(state),
            pumpBatteryChargeRemaining: nil,
            basalDeliveryState: state.basalDeliveryState,
            bolusState: state.bolusDeliveryState,
            insulinType: state.insulinType,
            deliveryIsUncertain: state.deliveryIsUncertain
        )
    }

    func setMustProvideBLEHeartbeat(_ mustProvideBLEHeartbeat: Bool) {
        self.mustProvideBLEHeartbeat = mustProvideBLEHeartbeat
    }
}
