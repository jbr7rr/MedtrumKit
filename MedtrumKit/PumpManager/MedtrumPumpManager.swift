import CoreBluetooth
import HealthKit
import LoopKit
import UIKit

public class MedtrumPumpManager: DeviceManager {
    public static let pluginIdentifier = "Medtrum"
    public let localizedTitle: String = "Medtrum Nano"

    public let managerIdentifier: String = "Medtrum"

    private let log = MedtrumLogger(category: "MedtrumPumpManager")

    public let pumpDelegate = WeakSynchronizedDelegate<PumpManagerDelegate>()
    private let statusObservers = WeakSynchronizedSet<PumpManagerStatusObserver>()

    public var state: MedtrumPumpState
    var oldState: MedtrumPumpState
    public var rawState: PumpManager.RawStateValue {
        state.rawValue
    }

    private let logDeviceIdentifierLock = NSLock()
    private var logDeviceIdentifierStorage = ""

    // Claimed before the bolus is sent: bolusDose is only set once the patch has accepted it
    private let bolusEnactLock = NSLock()
    private var isEnactingBolus = false

    /// for host-app logging
    var logDeviceIdentifier: String {
        logDeviceIdentifierLock.withLock { logDeviceIdentifierStorage }
    }

    private func refreshLogDeviceIdentifier() {
        let identifier = state.pumpSN.hexEncodedString()
        logDeviceIdentifierLock.withLock { logDeviceIdentifierStorage = identifier }
    }

    var bluetooth: BluetoothManager!
    init(state: MedtrumPumpState, bluetooth: BluetoothManager? = nil) {
        self.state = state
        oldState = MedtrumPumpState(rawValue: state.rawValue)
        self.bluetooth = bluetooth ?? BluetoothManager(knownPeripheralIdentifier: state.peripheralIdentifier)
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

        self.bluetooth.pumpManager = self
        MedtrumLogger.pumpManager = self
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        log.info("MedtrumPumpManager deallocated")
    }

    public func forgetBluetoothManager() {
        bluetooth?.pumpManager = nil
        bluetooth = nil
    }

    /// background sync, doesn't lock loops
    static let heartbeatSyncFreshnessInterval: TimeInterval = .minutes(2.5)

    /// start of the loop, try to avoid syncs
    static let loopSyncFreshnessInterval: TimeInterval = .minutes(4.5)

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
        // We do support rounding down to 0.00u
        supportedBolusVolumes.last(where: { $0 <= units }) ?? 0
    }

    public func roundToSupportedBasalRate(unitsPerHour: Double) -> Double {
        supportedBasalRates.last(where: { $0 <= unitsPerHour }) ?? 0
    }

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

    public func acknowledgeAlert(alertIdentifier _: LoopKit.Alert.AlertIdentifier, completion: @escaping ((any Error)?) -> Void) {
        completion(nil)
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

    /// While the patch is being stopped on request, the states it reports are not a base reset
    private(set) var isDeactivatingPatch = false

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

    private let backgroundTask = BackgroundTask()
    @objc func appMovedToBackground() {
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

    private func status(_ state: MedtrumPumpState) -> PumpManagerStatus {
        PumpManagerStatus(
            timeZone: TimeZone.current,
            device: device(state),
            pumpBatteryChargeRemaining: nil, // Patch pumps do not need to report back battery status
            basalDeliveryState: state.basalDeliveryState,
            bolusState: state.bolusDeliveryState,
            insulinType: state.insulinType
        )
    }

    func ensureCurrentPumpData(completion: ((Date?) -> Void)?) {
        let age = Date.now.timeIntervalSince(state.lastSync)

        guard let activatedAt = state.patchActivatedAt,
              age > Self.loopSyncFreshnessInterval ||
              Date.now.timeIntervalSince(activatedAt) < .minutes(4)
        else {
            log.info("Skipping status update -> data is fresh or not active: \(Int(age)) sec")
            completion?(nil)
            return
        }

        guard !state.pumpState.isSetup else {
            log.error("(ensureCurrentPumpData) patch not in active state yet")
            completion?(nil)
            return
        }

        syncPumpData(completion: completion)
    }

    func syncPumpData(completion: ((Date?) -> Void)?) {
        log.info("Sync pump data")

        #if targetEnvironment(simulator)
            pumpDelegate.notify { delegate in
                self.state.reservoir = Double(Int.random(in: 10 ..< 200))
                if self.state.initialReservoir == nil {
                    self.state.initialReservoir = self.state.reservoir
                }

                delegate?.pumpManager(self, didReadReservoirValue: self.state.reservoir, at: Date.now) { _ in }

                self.state.lastSync = Date.now
                self.notifyStateDidChange()

                completion?(nil)
            }
            return
        #endif

        ensureConnectedAndActive { error in
            if let error = error {
                self.log.error("Failed to connect: \(error.localizedDescription)")
                completion?(nil)
                return
            }

            let syncResult = self.bluetooth.write(SynchronizePacket())
            StateSyncer.fetchPatchTimeIfStale(pumpManager: self)

            switch syncResult {
            case let .failure(error):
                self.log.error("Failed to write: \(error.localizedDescription)")
                completion?(nil)
                return

            case let .success(data):
                guard let syncResponse = data as? SynchronizePacketResponse else {
                    self.log.error("Invalid response data...")
                    completion?(nil)
                    return
                }

                do {
                    self.log.info("Manual sync: \(String(data: try JSONEncoder().encode(syncResponse), encoding: .utf8) ?? "")")
                } catch {
                    self.log.warning("State update: Failed to encode JSON")
                }

                StateSyncer.sync(
                    syncResponse: syncResponse,
                    state: self.state,
                    pumpManager: self,
                    duringReconnect: false,
                    fullSync: true
                )

                completion?(Date.now)
            }
        }
    }

    func setMustProvideBLEHeartbeat(_ mustProvideBLEHeartbeat: Bool) {
        self.mustProvideBLEHeartbeat = mustProvideBLEHeartbeat
    }

    func createBolusProgressReporter(reportingOn: DispatchQueue) -> (any LoopKit.DoseProgressReporter)? {
        if let doseEntry = state.bolusDose {
            return MedtrumDoseProgressReporter(
                pumpManager: self,
                dose: doseEntry,
                reportingQueue: reportingOn
            )
        }

        return nil
    }

    func estimatedDuration(toBolus units: Double) -> TimeInterval {
        // 1.5 unit per minute
        units / 1.5 * TimeInterval(minutes: 1)
    }

    func enactBolus(
        units: Double,
        activationType: LoopKit.BolusActivationType,
        completion: @escaping (LoopKit.PumpManagerError?) -> Void
    ) {
        let claimed = bolusEnactLock.withLock {
            guard !isEnactingBolus, state.bolusState == .noBolus else {
                return false
            }
            isEnactingBolus = true
            return true
        }
        guard claimed else {
            log.error("Pump is in bolus state...")
            completion(.deviceState(MedtrumConnectError.isBolussing))
            return
        }

        let completion: (LoopKit.PumpManagerError?) -> Void = { error in
            self.bolusEnactLock.withLock { self.isEnactingBolus = false }
            completion(error)
        }

        guard state.basalState != .suspended else {
            log.error("Pump is suspended...")
            completion(.deviceState(MedtrumConnectError.isSuspended))
            return
        }

        let enactUnits = roundToSupportedBolusVolume(units: units)
        guard enactUnits > 0 else {
            log.error("Bolus of \(units)U is below the minimum bolus...")
            completion(.deviceState(MedtrumConnectError.isBelowMinimumBolus))
            return
        }

        let duration = estimatedDuration(toBolus: enactUnits)
        log.info("Enact bolus - \(enactUnits)U, \(duration)sec")

        ensureConnectedAndActive { error in
            if let error = error {
                self.log.error("Failed to connect: \(error.localizedDescription)")
                completion(.communication(error))
                return
            }

            let writeResult = self.bluetooth.write(SetBolusPacket(bolusAmount: enactUnits))
            if case let .failure(error) = writeResult {
                self.log.error("Failed to write: \(error.localizedDescription)")
                completion(.communication(error))
                return
            }

            let doseEntry = UnfinalizedDose(
                units: enactUnits,
                duration: duration,
                activationType: activationType,
                insulinType: self.state.insulinType
            )

            let events = [NewPumpEvent.bolus(unfinalizedDose: doseEntry)]
            self.emitPumpEvents(events, replacePendingEvents: false)

            self.state.bolusDose = doseEntry
            self.notifyStateDidChange()

            completion(nil)
        }
    }

    func cancelBolus(completion: @escaping (LoopKit.PumpManagerResult<LoopKit.DoseEntry?>) -> Void) {
        log.info("Cancelling bolus...")

        state.cancelingBolusSince = Date.now
        notifyStateDidChange()

        ensureConnectedAndActive { error in
            if let error = error {
                self.log.error("Failed to connect: \(error.localizedDescription)")
                self.state.cancelingBolusSince = nil
                self.notifyStateDidChange()

                completion(.failure(.communication(error)))
                return
            }

            let result = self.bluetooth.write(CancelBolusPacket())
            if case let .failure(error) = result {
                self.log.error("Failed to cancel bolus: \(error.localizedDescription)")
                self.state.cancelingBolusSince = nil
                self.notifyStateDidChange()

                completion(.failure(.communication(error)))
                return
            }

            self.log.info("Bolus cancelled!")

            guard let doseEntry = self.state.bolusDose else {
                self.state.cancelingBolusSince = nil
                self.notifyStateDidChange()

                completion(.success(nil))
                return
            }

            let dose = doseEntry.toDoseEntry()
            var events = self.runningTempBasal()
            events.append(NewPumpEvent.bolus(dose: dose))

            self.state.bolusDose = nil
            self.state.cancelingBolusSince = nil
            self.state.lastSync = Date.now
            self.notifyStateDidChange()

            self.emitPumpEvents(events)

            completion(.success(nil))
        }
    }

    func enactTempBasal(
        unitsPerHour: Double,
        for duration: TimeInterval,
        completion: @escaping (LoopKit.PumpManagerError?) -> Void
    ) {
        enactTempBasal(unitsPerHour: unitsPerHour, duration: duration, automatic: true, completion: completion)
    }

    func enactTempBasal(
        unitsPerHour: Double,
        duration: TimeInterval,
        automatic: Bool,
        completion: @escaping (LoopKit.PumpManagerError?) -> Void
    ) {
        let rate = roundToSupportedBasalRate(unitsPerHour: unitsPerHour)
        log.info("Setting temp basal at \(rate)U/hr for \(duration)s")

        guard state.bolusState == .noBolus else {
            log.error("Pump is in bolus state...")
            completion(.deviceState(MedtrumConnectError.isBolussing))
            return
        }

        ensureConnectedAndActive { error in
            if let error = error {
                self.log.error("Failed to connect: \(error.localizedDescription)")
                completion(.communication(error))
                return
            }

            if self.state.basalState == .tempBasal {
                // Need to cancel temp basal first before setting temp basal
                let cancelResult = self.bluetooth.write(CancelTempBasalPacket())
                if case let .failure(error) = cancelResult {
                    self.log.error("Failed to cancel temp basal: \(error.localizedDescription)")
                    completion(.communication(error))
                    return
                }

                self.state.basalState = .active
                self.log.info("Cancelled temp basal!")
            }

            if duration < .ulpOfOne {
                // Need to cancel temp basal, but is already cancelled
                // Only need to report back to algorithm
                self.reportScheduledBasal()

                completion(nil)
                return
            }

            let packet = SetTempBasalPacket(rate: rate, duration: duration)
            let tempBasalResult = self.bluetooth.write(packet)

            if case let .failure(error) = tempBasalResult {
                self.log.error("Failed to set temp basal: \(error.localizedDescription)")

                // the cancel already succeeded, but new TBR failed - the patch is running the scheduled basal now
                self.reportScheduledBasal()

                completion(.communication(error))
                return
            }

            self.log.info("Set temp basal!")

            let tempBasalDose = UnfinalizedDose(
                tempRate: rate,
                duration: duration,
                insulinType: self.state.insulinType,
                automatic: automatic
            )
            var events = self.finalizedTempBasal(endedAt: Date.now)
            events.append(NewPumpEvent.tempBasal(dose: tempBasalDose.toDoseEntry(isMutable: true)))

            self.state.basalDose = tempBasalDose
            self.state.basalState = .tempBasal
            self.state.lastSync = Date.now
            self.notifyStateDidChange()

            self.emitPumpEvents(events)

            completion(nil)
        }
    }

    private func reportScheduledBasal() {
        let now = Date.now
        var events = finalizedTempBasal(endedAt: now)

        let basalDose = UnfinalizedDose(
            basalRate: state.currentBaseBasalRate,
            insulinType: state.insulinType,
            startDate: now
        )

        events.append(NewPumpEvent.basal(dose: basalDose.toDoseEntry()))

        state.basalDose = basalDose
        state.lastSync = Date.now
        notifyStateDidChange()

        emitPumpEvents(events)
    }

    func suspendDelivery(completion: @escaping ((any Error)?) -> Void) {
        suspendPatch(duration: .minutes(120), completion: completion)
    }

    func suspendPatch(duration: TimeInterval, completion: @escaping ((any Error)?) -> Void) {
        log.info("Suspending delivery...")

        ensureConnectedAndActive { error in
            if let error = error {
                self.log.error("Failed to connect: \(error.localizedDescription)")
                completion(error)
                return
            }

            let result = self.bluetooth.write(SuspendPumpPacket(duration: duration))
            if case let .failure(error) = result {
                self.log.error("Failed to suspend delivery: \(error.localizedDescription)")
                completion(error)
                return
            }

            let start = Date.now
            let basalDose = UnfinalizedDose(suspendStartTime: start)

            var events = self.finalizedTempBasal(endedAt: start)
            events.append(NewPumpEvent.suspend(dose: basalDose.toDoseEntry()))

            self.state.basalDose = basalDose
            self.state.basalState = .suspended
            self.state.lastSync = Date.now
            self.notifyStateDidChange()

            self.emitPumpEvents(events)

            self.log.info("Delivery suspended for \(duration.minutes) min!")
            completion(nil)
        }
    }

    func resumeDelivery(completion: @escaping ((any Error)?) -> Void) {
        log.info("Resuming delivery...")

        ensureConnectedAndActive { error in
            if let error = error {
                self.log.error("Failed to connect: \(error.localizedDescription)")
                completion(error)
                return
            }

            let response = self.bluetooth.write(ResumePumpPacket())
            if case let .failure(error) = response {
                self.log.error("Failed to resume delivery: \(error.localizedDescription)")
                completion(error)
                return
            }

            self.log.info("Resumed delivery!")

            let resumeDose = UnfinalizedDose(
                resumeStartTime: Date.now,
                insulinType: self.state.insulinType
            )

            var events = self.runningTempBasal()
            events.append(NewPumpEvent.resume(dose: resumeDose.toDoseEntry()))

            self.state.basalDose = resumeDose
            self.state.basalState = .active
            self.state.lastSync = Date.now
            self.notifyStateDidChange()

            self.emitPumpEvents(events)

            completion(nil)
        }
    }

    func syncBasalRateSchedule(
        items: [LoopKit.RepeatingScheduleValue<Double>],
        completion: @escaping (Result<LoopKit.BasalRateSchedule, any Error>) -> Void
    ) {
        log.info("Sync-ing basal schedule...")
        guard let basalSchedule = DailyValueSchedule<Double>(dailyItems: items) else {
            completion(.failure(NSError(domain: "Basal schedule is empty...", code: -1)))
            return
        }

        ensureConnectedAndActive { error in
            if let error = error {
                self.log.error("Failed to connect: \(error.localizedDescription)")
                completion(.failure(error))
                return
            }

            let schedule = BasalSchedule(entries: items)
            let packet = SetBasalProfilePacket(basalProfile: schedule.toData())
            let result = self.bluetooth.write(packet)

            if case let .failure(error) = result {
                self.log.error("Failed to sync basal schedule: \(error.localizedDescription)")
                completion(.failure(error))
                return
            }

            self.state.basalSchedule = schedule
            self.state.lastSync = Date.now
            self.notifyStateDidChange()

            self.log.info("Basal schedule sync complete!")

            completion(.success(basalSchedule))
        }
    }

    func syncDeliveryLimits(
        limits: LoopKit.DeliveryLimits,
        completion: @escaping (Result<LoopKit.DeliveryLimits, any Error>) -> Void
    ) {
        log.warning("Skipping sync delivery limits (not supported by Medtrum)")
        completion(.success(limits))
    }

    func primePatch(_ completion: @escaping (MedtrumPrimePatchResult) -> Void) {
        log.info("Start priming patch...")

        if state.pumpSN.isEmpty {
            // Need to scan for pump base first
            log.warning("No pump base known yet...")
            completion(.failure(error: .noKnownPumpBase))
            return
        }

        if state.sessionToken.isEmpty {
            log.debug("Refreshing session token...")

            // Patch has been disabled and thus a new session token is needed
            state.sessionToken = Crypto.genSessionToken()
            notifyStateDidChange()
        }

        bluetooth.ensureConnected { error in
            if let error = error {
                self.log.error("Failed to connect to pump: \(error)")
                completion(.failure(error: .connectionFailure(reason: error.errorDescription ?? "EMPTY")))
                return
            }

            guard !self.state.pumpState.isTerminated else {
                self.log.error("Cannot prime, patch session is over: \(self.state.pumpState.description)")
                completion(.failure(error: .patchNotPrimeable(state: self.state.pumpState)))
                return
            }

            guard self.state.pumpState.isBeforePriming else {
                self.log.info("Patch is already priming or primed!")
                completion(.success)
                return
            }

            guard self.state.pumpState == .filled else {
                self.log.warning("Patch is not filled yet, refusing to prime. State: \(self.state.pumpState)")
                completion(.failure(error: .patchNotFilled(state: self.state.pumpState)))
                return
            }

            let primeResult = self.bluetooth.write(PrimePacket())
            if case let .failure(error) = primeResult {
                self.log.error("Failed to start priming pump: \(error)")
                completion(.failure(error: .unknownError(reason: error)))
                return
            }

            self.log.info("Priming has started!")
            completion(.success)
        }
    }

    func activatePatch(_ completion: @escaping (MedtrumActivatePatchResult) -> Void) {
        log.info("Activate patch pump...")

        bluetooth.ensureConnected { error in
            if let error = error {
                self.log.error("Failed to connect to pump: \(error)")
                completion(.failure(error: .connectionFailure(reason: error.errorDescription ?? "EMPTY")))
                return
            }

            guard !self.state.pumpState.isTerminated else {
                self.log.error("Cannot activate, patch session is over: \(self.state.pumpState.description)")
                completion(.failure(error: .patchNotActivatable(state: self.state.pumpState)))
                return
            }

            guard !self.state.pumpState.isRunning else {
                // The patch activated, but its answer was lost: the session it starts is not started yet
                if self.state.patchSessionEnded {
                    // Its id is not taken from what the connect synced, which can be stale with no session: the first
                    // status after this sets it, and payloads are not checked against an id until then. It may have
                    // suspended since - the connect synced its status, and notifications keep it current while connected.
                    self.log.warning("Patch already activated, but its session was not started - starting it")
                    let start = Date.now
                    // It activated before now: at the start time the connect synced, if that is the new patch's. The
                    // previous patch's - kept since, or synced before it disconnected - is from before its deactivation.
                    let activatedAt: Date
                    if let syncedActivation = self.state.patchActivatedAt,
                       let deactivatedAt = self.state.previousPatch?.deactivatedAt,
                       syncedActivation > deactivatedAt, syncedActivation <= start
                    {
                        activatedAt = syncedActivation
                    } else {
                        activatedAt = start
                    }
                    self.startPatchSession(
                        patchId: Data(),
                        at: start,
                        activatedAt: activatedAt,
                        isDelivering: self.state.pumpState.isDelivering
                    )
                }

                self.log.info("Patch already activated!")
                completion(.success)
                return
            }

            StateSyncer.syncTime(pumpManager: self)

            let packet = ActivatePacket(
                expirationTimer: self.state.expiryMode.timer,
                alarmSetting: self.state.alarmSetting,
                hourlyMaxInsulin: self.state.maxHourlyInsulin,
                dailyMaxInsulin: self.state.maxDailyInsulin,
                currentTDD: 0,
                basalProfile: self.state.basalSchedule.toData()
            )
            let result = self.bluetooth.write(packet)
            switch result {
            case let .failure(error):
                self.log.error("Failed to activate pump: \(error)")
                completion(.failure(error: .unknownError(reason: error.localizedDescription)))
                return

            case let .success(data):
                guard let data = data as? ActivatePacketResponse else {
                    self.log.error("Failed to parse response...")
                    completion(.failure(error: .unknownError(reason: "Failed to parse response...")))
                    return
                }

                let start = Date.now
                self.startPatchSession(patchId: data.patchId, at: start, activatedAt: start, isDelivering: true)

                self.log.info("Patch activated!")
                completion(.success)
                return
            }
        }
    }

    func deactivatePatch(_ completion: @escaping (MedtrumDeactivatePatchResult) -> Void) {
        log.info("Deactivate patch pump...")

        // The sync that runs as part of connecting can find that the base has reset, and end the
        // session before we get to stop it - see `handleBaseReset`. It also drops the link, which
        // usually fails the connect. Either way the patch is no longer active.
        let hadActivePatch = !state.pumpState.isSetup
        let sessionEndedWhileConnecting = { hadActivePatch && self.state.pumpState.isSetup }

        bluetooth.ensureConnected { error in
            if sessionEndedWhileConnecting() {
                self.log.info("Patch session already ended while connecting, nothing left to deactivate")
                completion(.success)
                return
            }

            if let error = error {
                self.log.error("Failed to connect to pump: \(error)")
                completion(.failure(error: .connectionFailure))
                return
            }

            self.isDeactivatingPatch = true
            defer { self.isDeactivatingPatch = false }

            let result = self.bluetooth.write(StopPatchPacket())
            if case let .failure(error) = result {
                self.log.error("Failed to deactivate pump: \(error)")
                completion(.failure(error: .unknownError(reason: error.localizedDescription)))
                return
            }

            // Connected: the connect synced the patch's status, and its notifications have kept it current since
            self.endPatchSession(at: Date.now, statusIsCurrent: true)

            self.log.info("Patch deactivated")
            completion(.success)

            self.bluetooth.disconnect(force: true)
        }
    }

    func forceDeactivatePatch() {
        log.info("Force deactivating patch...")

        endPatchSession(at: Date.now, statusIsCurrent: false)

        bluetooth.disconnect(force: true)
    }

    /// The base rebooted underneath an activated patch: it came back as a blank, never activated
    /// patch and is not delivering anything. The session cannot be resumed, so it ends here.
    func handleBaseReset(deliveryStoppedAt: Date) {
        log.error("Pump base has reset, patch session is lost - delivery stopped at \(deliveryStoppedAt)")

        // A terminated patch has already raised its own alert, and was not delivering anyway
        let wasRunning = state.pumpState.isRunning

        // What the patch did last is as of the last status of it, before the base went down
        endPatchSession(at: deliveryStoppedAt, statusIsCurrent: false)

        bluetooth.disconnect(force: true)

        if wasRunning {
            emitAlert(alertType: .baseResetNotification)
        }
    }

    /// The new patch delivers on its schedule from `start` - unless it is not delivering: then the suspend reported stays
    /// outstanding, for the first status that shows it delivering to resume. Its expiry counts from `activatedAt`.
    private func startPatchSession(patchId: Data, at start: Date, activatedAt: Date, isDelivering: Bool) {
        if state.expiryMode == .default {
            // Issued now, due a set time after the activation
            let delay = max(0, state.notificationAfterActivation - start.timeIntervalSince(activatedAt))
            emitAlert(alertType: .patchExpiredNotification(after: delay))
        }

        var events: [NewPumpEvent] = []
        if !state.patchSessionEnded {
            // The previous patch was replaced without deactivating it - it fell off, or was swapped outside the app. When it
            // stopped is unknown, so it is taken to have delivered until `start`: a temp basal or a bolus in flight ends
            // there, and the schedule runs from there. No suspend: a host can take one with a resume at the same time as
            // never ending.
            log.warning("Previous patch session was not ended, ending its delivery at activation")
            events.append(contentsOf: finalizedTempBasal(endedAt: start))
            events.append(contentsOf: finalizeInterruptedBolus())
        }

        events.append(NewPumpEvent.replacedPump(date: start))
        if isDelivering {
            let resumeDose = UnfinalizedDose(
                resumeStartTime: start,
                insulinType: state.insulinType
            )
            if state.basalDose.type == .suspend {
                // Only a suspend that was reported gets a resume: a host can take one without it as suspended before it
                events.append(NewPumpEvent.resume(dose: resumeDose.toDoseEntry()))
            } else if !state.patchSessionEnded {
                let basalDose = UnfinalizedDose(
                    basalRate: state.currentBaseBasalRate,
                    insulinType: state.insulinType,
                    startDate: start
                )
                events.append(NewPumpEvent.basal(dose: basalDose.toDoseEntry()))
            }

            state.basalDose = resumeDose
            // What commands check: the old patch may have left it suspended or running a temp basal, and it would
            // stay so until the first status that shows the new patch's basal
            state.basalState = .active
        } else {
            // A resume now would count the time until the patch resumes as delivered. The suspend outstanding - the old
            // session's, or one the status that showed it suspended recorded - stays, for the first status
            // that shows it delivering to resume.
            state.basalState = .suspended
        }

        state.patchSessionEnded = false
        state.initialReservoir = nil
        state.patchId = patchId
        state.patchActivatedAt = activatedAt
        state.lastSync = Date.now
        notifyStateDidChange()

        emitPumpEvents(events)
    }

    /// The patch session is over: delivery stopped at `stoppedAt`, unless it is known to have stopped already
    private func endPatchSession(at deliveryStoppedAt: Date, statusIsCurrent: Bool) {
        // Delivery cannot have stopped before the running dose began
        let stoppedAt = max(deliveryStoppedAt, state.basalDose.startDate)

        // Ended already - a force after a deactivation, or no session started since: the previous patch is recorded
        if !state.patchSessionEnded {
            state.previousPatch = PreviousPatch(
                patchId: state.patchId,
                lastStateRaw: state.pumpState.rawValue,
                lastSyncAt: state.lastSync,
                battery: state.battery,
                activatedAt: state.patchActivatedAt ?? Date.distantPast,
                deactivatedAt: stoppedAt,
                initialReservoirLevel: state.initialReservoir,
                reservoirLevel: state.reservoir
            )
        }

        // Suspended already - by the patch halting, or by a suspend - its suspend was reported then. A second, later one
        // would have a host that keeps only the last count the time between the two as delivered. That holds only while
        // the patch can't have resumed: a suspend can end on its own, unseen while out of range, so it takes a state the
        // patch never leaves, one it never delivered in or no longer does, or a current one that shows it not delivering.
        // Otherwise the suspend is reported now.
        let hasStopped = state.basalDose.type == .suspend &&
            (state.pumpState.isTerminated || state.pumpState.isSetup || (statusIsCurrent && !state.pumpState.isDelivering))
        let events = hasStopped ? finalizeInterruptedBolus() : stoppedDelivery(at: stoppedAt)

        retractExpiryAlert()
        state.patchId = Data()
        state.pumpState = .none
        state.backupSessionToken = state.sessionToken
        state.sessionToken = Data()
        state.initialReservoir = nil
        state.patchSessionEnded = true
        state.lastSync = Date.now
        state.basalState = .suspended
        notifyStateDidChange()

        emitPumpEvents(events)
    }

    /// Delivery stopped at `stoppedAt`: a temp basal or a bolus in flight ends there, and the suspend starts
    private func stoppedDelivery(at stoppedAt: Date) -> [NewPumpEvent] {
        var events = finalizedTempBasal(endedAt: stoppedAt)
        events.append(contentsOf: finalizeInterruptedBolus())

        let suspendDose = UnfinalizedDose(suspendStartTime: stoppedAt)
        events.append(NewPumpEvent.suspend(dose: suspendDose.toDoseEntry()))
        state.basalDose = suspendDose

        return events
    }

    func clearAlert(alertType: AlertType, completion: @escaping (Bool) -> Void) {
        log.info("Clearing alert - alertType: \(alertType.rawValue)")

        ensureConnectedAndActive { error in
            if let error = error {
                self.log.error("Failed to connect to pump: \(error)")
                completion(false)
                return
            }

            let clearAlertResult = self.bluetooth.write(ClearAlertPacket(alertType: alertType))
            if case let .failure(error) = clearAlertResult {
                self.log.error("Failed to clear alert: \(error)")
                completion(false)
                return
            }

            let resumeResult = self.bluetooth.write(ResumePumpPacket())
            if case let .failure(error) = resumeResult {
                self.log.error("Failed to resume patch: \(error)")
                completion(false)
                return
            }

            self.syncPumpData { _ in
                self.log.info("Alert cleared!")
                completion(true)
            }
        }
    }

    func updatePatchSettings(completion: @escaping (MedtrumUpdatePatchResult) -> Void) {
        log.info("Update patch settings...")

        ensureConnectedAndActive { error in
            if let error = error {
                self.log.error("Failed to connect to pump: \(error)")
                completion(.failure(error: .connectionFailure))
                return
            }

            let package = SetPatchPacket(
                alarmSettings: self.state.alarmSetting,
                hourlyMaxInsulin: self.state.maxHourlyInsulin,
                dailyMaxInsulin: self.state.maxDailyInsulin,
                expirationTimer: self.state.expiryMode.timer
            )
            let result = self.bluetooth.write(package)
            if case let .failure(error) = result {
                self.log.error("Failed to update settings: \(error)")
                completion(.failure(error: .unknownError(reason: error.localizedDescription)))
                return
            }

            self.log.info("Patch settings updated!")
            completion(.success)
        }
    }

    func addStatusObserver(_ observer: PumpManagerStatusObserver, queue: DispatchQueue) {
        statusObservers.insert(observer, queue: queue)
    }

    func removeStatusObserver(_ observer: PumpManagerStatusObserver) {
        statusObservers.removeElement(observer)
    }

    func notifyStateDidChange() {
        refreshLogDeviceIdentifier()

        DispatchQueue.main.async {
            let status = self.status(self.state)
            let oldStatus = self.status(self.oldState)

            self.pumpDelegate.notify { delegate in
                delegate?.pumpManagerDidUpdateState(self)
                delegate?.pumpManager(self, didUpdate: status, oldStatus: oldStatus)
            }

            self.statusObservers.forEach { observer in
                observer.pumpManager(self, didUpdate: status, oldStatus: oldStatus)
            }

            self.oldState = MedtrumPumpState(rawValue: self.state.rawValue)
        }
    }

    // Loop keeps a pending delayed alert when one with the same identifier is issued again,
    // so the old patch's reminder must go before the next patch schedules its own.
    private func retractExpiryAlert() {
        let identifier = MedtrumAlert.patchExpiredNotification(after: 0).alert.identifier
        pumpDelegate.notify { delegate in
            delegate?.retractAlert(identifier: identifier)
        }
    }

    internal func emitAlert(alertType: MedtrumAlert) {
        pumpDelegate.notify { delegate in
            delegate?.issueAlert(alertType.alert)

            if let pumpEvent = NewPumpEvent.alert(type: alertType) {
                delegate?.pumpManager(
                    self,
                    hasNewPumpEvents: [pumpEvent],
                    lastReconciliation: self.state.lastSync,
                    replacePendingEvents: false,
                    completion: { error in
                        if let error = error {
                            self.handlePumpDelegateError(method: "hasNewPumpEvents", error)
                        }
                    }
                )
            }
        }
    }

    func updateBolusProgress(delivered: Double, completed: Bool, useEstimatedEndDate: Bool) {
        guard let doseEntry = state.bolusDose else {
            return
        }

        doseEntry.deliveredUnits = delivered

        if !completed {
            return
        }

        let dose = doseEntry.toDoseEntry(useEstimatedEndDate: useEstimatedEndDate)
        var events = runningTempBasal()
        events.append(NewPumpEvent.bolus(dose: dose))

        state.bolusDose = nil
        state.lastSync = Date.now
        notifyStateDidChange()

        pumpDelegate.notify { delegate in
            guard let delegate = delegate else {
                return
            }

            delegate.pumpManager(
                self,
                didReadReservoirValue: self.state.reservoir.rounded(toPlaces: 1),
                at: self.state.lastSync
            ) { result in
                switch result {
                case let .failure(error):
                    self.handlePumpDelegateError(method: "didReadReservoirValue", error)
                case .success:
                    break
                }
            }
        }

        emitPumpEvents(events)
    }

    func checkBolusDone() {
        guard let doseEntry = state.bolusDose else {
            // No bolus was in progress during disconnect
            return
        }

        log.warning("Bolus was not completed... \(doseEntry.deliveredUnits) U of the \(doseEntry.value) U")

        // We assume the bolus has completed, but did not receive completed event
        // due to being disconnected for too long
        doseEntry.deliveredUnits = doseEntry.value
        let dose = doseEntry.toDoseEntry(useEstimatedEndDate: true)
        var events = runningTempBasal()
        events.append(NewPumpEvent.bolus(dose: dose))

        state.lastSync = Date.now
        state.bolusDose = nil
        notifyStateDidChange()

        pumpDelegate.notify { delegate in
            guard let delegate = delegate else {
                self.log.warning("No pump delegate, not notifying...")
                return
            }

            delegate.pumpManager(self, didError: .uncertainDelivery)
        }

        emitPumpEvents(events)
    }

    private func finalizeInterruptedBolus() -> [NewPumpEvent] {
        guard let doseEntry = state.bolusDose else {
            return []
        }

        log.warning(
            "Patch session ended during a bolus... \(doseEntry.deliveredUnits) U of the \(doseEntry.value) U"
        )

        let dose = doseEntry.toDoseEntry()
        state.bolusDose = nil

        pumpDelegate.notify { delegate in
            guard let delegate = delegate else {
                self.log.warning("No pump delegate, not notifying...")
                return
            }

            delegate.pumpManager(self, didError: .uncertainDelivery)
        }

        return [NewPumpEvent.bolus(dose: dose)]
    }

    private func ensureConnectedAndActive(_ completion: @escaping (MedtrumConnectError?) -> Void) {
        guard !state.pumpState.isSetup else {
            log.warning("No active patch, failing immediately")
            completion(.failedToFindDevice)
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else {
                completion(.failedToFindDevice)
                return
            }

            self.bluetooth.ensureConnected(completion)
        }
    }

    private func handlePumpDelegateError(method: String, _ error: Error, _ function: String = #function, _ line: Int = #line) {
        let logLine = "Received pump delegate error in \(method): \(error) at \(function):\(line)"
        log.error(logLine)
        logDeviceCommunication(logLine, type: .error)
    }

    internal func logDeviceCommunication(_ message: String, type: DeviceLogEntryType = .send) {
        // Not dispatching here; if delegate queue is blocked, timestamps will be delayed
        pumpManagerDelegate?.deviceManager(
            self,
            logEventForDeviceIdentifier: logDeviceIdentifier,
            type: type,
            message: message,
            completion: nil
        )
    }

    /// The current temp basal (if any), reported as still running
    private func runningTempBasal() -> [NewPumpEvent] {
        guard state.basalDose.type == .tempBasal else {
            return []
        }

        return [NewPumpEvent.tempBasal(dose: state.basalDose.toDoseEntry(isMutable: true))]
    }

    /// The current temp basal (if any), finalized as having stopped at `endedAt`
    private func finalizedTempBasal(endedAt: Date) -> [NewPumpEvent] {
        guard state.basalDose.type == .tempBasal else {
            return []
        }

        return [NewPumpEvent.tempBasal(dose: state.basalDose.toDoseEntry(isMutable: false, endDate: endedAt))]
    }

    func emitReservoirLevel() {
        pumpDelegate.notify { delegate in
            delegate?.pumpManager(
                self,
                didReadReservoirValue: self.state.reservoir.rounded(toPlaces: 1),
                at: Date.now
            ) { result in
                switch result {
                case let .failure(error):
                    self.handlePumpDelegateError(method: "didReadReservoirValue", error)
                case .success:
                    break
                }
            }
        }
    }

    func emitPumpEvents(_ events: [NewPumpEvent], replacePendingEvents: Bool = true) {
        var events = events

        // With `replacePendingEvents` the host drops every mutable dose it holds.
        // Anything still in flight has to be in here, otherwise it disappears from
        // the host's history until we report it again later.
        if replacePendingEvents {
            if let bolusDose = state.bolusDose, !events.contains(where: { $0.type == .bolus }) {
                events.append(NewPumpEvent.bolus(unfinalizedDose: bolusDose))
            }

            if !events.contains(where: { $0.type == .tempBasal }) {
                events.append(contentsOf: runningTempBasal())
            }
        }

        pumpDelegate.notify { delegate in
            guard let delegate = delegate else {
                self.log.warning("No pump delegate, not notifying...")
                return
            }

            delegate.pumpManager(
                self,
                hasNewPumpEvents: events,
                lastReconciliation: self.state.lastSync,
                replacePendingEvents: replacePendingEvents
            ) { error in
                if let error = error {
                    self.handlePumpDelegateError(method: "hasNewPumpEvents", error)
                }
            }
        }
    }
}
