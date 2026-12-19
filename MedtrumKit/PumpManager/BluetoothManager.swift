import CoreBluetooth

/// The connection to the patch as the pump manager drives it: connect, send a command and wait for its
/// answer, drop the link. The statuses the patch pushes travel the other way, to `pumpManager`.
///
/// `BluetoothManager` is the only real one - this exists so the manager can be driven without
/// CoreBluetooth, which the unit tests do with a scripted link. The UI keeps the concrete
/// `BluetoothManager` for scanning, pairing and the connection state.
protocol MedtrumLink: AnyObject {
    /// Receives the statuses the patch pushes. The real link holds it weakly.
    var pumpManager: MedtrumPumpManager? { get set }

    /// Calls back once the session is usable, or with why it is not
    func ensureConnected(_ completion: @escaping (MedtrumConnectError?) -> Void)

    /// Sends a command and blocks until its answer arrives or `timeout` passes - which covers the wait for a write
    /// ahead of it on the link too: not sent, and timed out, if that is not done by then. Nil: no limit on that wait, and
    /// `PeripheralManager.writeTimeout` for the answer. A late answer is dropped: its sequence byte is no longer the one
    /// awaited.
    func write(_ packet: any MedtrumBasePacketProtocol, timeout: TimeInterval?) -> MedtrumWriteResult<Any>

    func disconnect(force: Bool)
}

extension MedtrumLink {
    /// Sends a command and blocks until its answer arrives or the write times out
    func write(_ packet: any MedtrumBasePacketProtocol) -> MedtrumWriteResult<Any> {
        write(packet, timeout: nil)
    }
}

class BluetoothManager: NSObject, CBCentralManagerDelegate, MedtrumLink {
    public weak var pumpManager: MedtrumPumpManager? {
        didSet {
            // The first state report usually arrives before this is set - see `identifierAtLaunch` -
            // and would otherwise never be recorded if the radio does not change afterwards.
            managerQueue.async {
                self.recordBluetoothState()
            }
        }
    }

    let logger = MedtrumLogger(category: "BluetoothManager")

    var manager: CBCentralManager!
    let managerQueue = DispatchQueue(label: "com.nightscout.MedtrumKit.bluetoothManagerQueue", qos: .unspecified)

    private var peripheral: CBPeripheral?
    private var peripheralManager: PeripheralManager?
    private var forcedDisconnect: Bool = false

    private var scanCompletion: ((MedtrumScanResult) -> Void)?

    private var attempt: ConnectAttempt?

    private var reconnectAttempts = 0
    private var reconnectTask: Task<Void, Never>?

    // MUST NOT be called from within managerQueue - deadlock
    public var isConnected: Bool {
        managerQueue.sync { isConnectedOnQueue }
    }

    /// a live link alone is not yet a usable session
    private var isConnectedOnQueue: Bool {
        if let peripheral = peripheral, peripheral.state == .connected, peripheralManager?.isReady == true {
            return true
        }

        return false
    }

    deinit {
        logger.info("BluetoothManager deallocated")
    }

    /// The identifier we were paired with when the central was created. `CBCentralManager` can
    /// deliver `willRestoreState` on `managerQueue` the moment it exists - which is inside
    /// `MedtrumPumpManager.init`, before that initialiser reaches `bluetooth.pumpManager = self` - so
    /// restoration cannot rely on reading the identifier off `pumpManager`. It is only read while
    /// validating restoration, which happens once at creation and therefore before anything can
    /// change it; `pumpManager` is the authority everywhere else.
    private let identifierAtLaunch: UUID?

    init(knownPeripheralIdentifier: UUID?, restoresState: Bool = true) {
        identifierAtLaunch = knownPeripheralIdentifier

        super.init()

        let options: [String: Any] = restoresState
            ? [CBCentralManagerOptionRestoreIdentifierKey: "com.nightscout.MedtrumKit.bluetoothManager"]
            : [:]
        managerQueue.sync {
            self.manager = CBCentralManager(delegate: self, queue: managerQueue, options: options)
        }
    }

    private func startScan(_ completion: @escaping (_ result: MedtrumScanResult) -> Void) {
        if let pumpManager = self.pumpManager, pumpManager.state.pumpSN.isEmpty {
            completion(.failure(error: .noSerialNumberAvailable))
            return
        }
        guard manager.state == .poweredOn else {
            completion(.failure(error: .invalidBluetoothState(state: manager.state)))
            return
        }

        if manager.isScanning {
            manager.stopScan()
        }

        scanCompletion = completion
        manager.scanForPeripherals(withServices: [])

        logger.info("Started scanning")
        // TODO: Add scan timeout - 15s?
    }

    private func connect(peripheral: CBPeripheral) {
        if manager.isScanning {
            manager.stopScan()
            scanCompletion = nil
        }

        // cancelling a pending connect does not always produce a didDisconnect
        forcedDisconnect = false

        self.peripheral = peripheral

        // a connect from an earlier attempt can still be pending
        guard peripheral.state != .connecting else {
            logger.info("Connect already pending, waiting on it")
            return
        }

        logger.info("Connecting to \(peripheral)")
        manager.connect(peripheral)
    }

    /// anything that mutates connection state must check this.
    private func isCurrent(_ candidate: CBPeripheral) -> Bool {
        candidate.identifier == peripheral?.identifier
    }

    /// Disconnects only if `manager` is still the one driving the link
    func disconnect(ifCurrent candidate: PeripheralManager) {
        managerQueue.async {
            guard self.peripheralManager === candidate else {
                return
            }

            self.disconnectOnQueue(force: false)
        }
    }

    /// Hands a result to a caller. Never on the current thread: completions issue blocking BLE
    /// writes: from the main thread that freezes the UI for up to 30s per packet (syncPumpTime
    /// sends three), and from managerQueue - which every caller of this is now on - it would
    /// deadlock outright, since that is the queue the response has to be delivered on.
    private func report(_ error: MedtrumConnectError?, to completion: @escaping (MedtrumConnectError?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            completion(error)
        }
    }

    /// Reports `attempt` to everyone waiting on it, if nobody has yet. Must be called on
    /// `managerQueue`.
    private func finish(_ attempt: ConnectAttempt, _ error: MedtrumConnectError?) {
        guard attempt.claim() else {
            return
        }

        if self.attempt === attempt {
            self.attempt = nil
        }

        if error == nil {
            reconnectAttempts = 0
            reconnectTask?.cancel()
            reconnectTask = nil
            rememberPeripheral()
        } else if case .bluetoothUnavailable = error {
            logger.info("Not scheduling a reconnect: waiting for Bluetooth to come back instead")
        } else {
            scheduleReconnect()
        }

        for completion in attempt.takeCompletions() {
            report(error, to: completion)
        }
    }

    private func rememberPeripheral() {
        guard let pumpManager, let peripheral, pumpManager.state.peripheralIdentifier != peripheral.identifier else {
            return
        }

        pumpManager.state.peripheralIdentifier = peripheral.identifier
        pumpManager.notifyStateDidChange()
    }

    /// Must be called on `managerQueue`.
    private func scheduleReconnect() {
        // `ensureConnectedOnQueue` can retrieve the peripheral from stored identifier
        guard peripheral != nil || pumpManager?.state.peripheralIdentifier != nil else {
            // otherwise we would be retrying a scan, which doesn't work in the background
            return
        }

        let seconds: TimeInterval = reconnectAttempts == 0
            ? 0
            : min(TimeInterval(1 << min(reconnectAttempts, 6)), 60)
        reconnectAttempts += 1

        logger.info("Scheduling reconnect #\(reconnectAttempts) in \(Int(seconds))s")

        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            if seconds > 0 {
                try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
                if Task.isCancelled {
                    return
                }
            }

            guard let self else {
                return
            }

            managerQueue.async {
                guard self.attempt == nil,
                      !self.isConnectedOnQueue,
                      self.peripheral != nil || self.pumpManager?.state.peripheralIdentifier != nil
                else {
                    return
                }

                self.ensureConnectedOnQueue({ error in
                    if let error = error {
                        self.logger.warning("Failed to auto-reconnect: \(error)")
                    }
                }, patience: .untilResolved)
            }
        }
    }

    func ensureConnected(_ completion: @escaping (MedtrumConnectError?) -> Void) {
        managerQueue.async {
            self.ensureConnectedOnQueue(completion)
        }
    }

    private func ensureConnectedOnQueue(
        _ completion: @escaping (MedtrumConnectError?) -> Void,
        patience: ConnectAttempt.Patience = .bounded
    ) {
        // Wait on the connect already in flight instead of failing. A connect owns the link for as
        // long as auth, synchronize and subscribe take, and anything the loop or the user asks for
        // in that window used to be turned away outright - a bolus issued in the same second as a
        // reconnect would fail while the link it needed came up moments later.
        if let inFlight = attempt {
            logger.debug("EnsureConnected is already running, waiting on it")
            inFlight.addCompletion(completion, patience: patience)

            // Only for a pending connect. Past didConnect the attempt carries the session watchdog
            // instead, on a much longer budget, and re-arming would cut that down to 15s - failing
            // every waiter and forcing a reconnect while auth was still well inside its allowance.
            // Nothing needs re-arming there anyway: a terminal deadline is always armed, whereas a
            // pending connect with nobody left waiting on it carries no timer at all.
            if !inFlight.deadlineIsTerminal {
                armTimeout(inFlight, seconds: .seconds(15))
            }

            return
        }

        let attempt = ConnectAttempt(completion, patience: patience)
        self.attempt = attempt

        if isConnectedOnQueue {
            logger.debug("Already connect!")
            finish(attempt, nil)
            return
        }

        guard manager.state == .poweredOn else {
            logger.error("Bluetooth is unavailable: \(manager.state.rawValue)")
            finish(attempt, .bluetoothUnavailable(state: manager.state))
            return
        }

        if let peripheral = peripheral, peripheral.state == .connected {
            logger.warning("Connected but the session is not ready, dropping the link to rebuild it")
            armTimeout(attempt, seconds: .seconds(15))
            manager.cancelPeripheralConnection(peripheral)
            return
        }

        if let peripheral = peripheral {
            // We've the peripheral reference to a previous connection
            // Just try to reconnect
            logger.info("Reconnecting to the peripheral of the previous connection")
            armTimeout(attempt, seconds: .seconds(15))
            connect(peripheral: peripheral)
            return
        }

        // We lost the reference but know which device we are paired with. Ask CoreBluetooth for it
        // back rather than scanning: a connect to a known peripheral is honoured in the background
        // (and stays pending until the pump is in range again), while a scan only ever discovers
        // anything while the app is in the foreground.
        if manager.state == .poweredOn,
           let identifier = pumpManager?.state.peripheralIdentifier,
           let peripheral = manager.retrievePeripherals(withIdentifiers: [identifier]).first
        {
            logger.info("Retrieved known peripheral \(identifier), reconnecting")
            armTimeout(attempt, seconds: .seconds(15))
            connect(peripheral: peripheral)
            return
        }

        guard var pumpSNState = pumpManager?.state.pumpSN else {
            logger.error("No pump serial number found")
            finish(attempt, .failedToFindDevice)
            return
        }

        pumpSNState = Data(pumpSNState.reversed())

        // We are disconnected and have no reference to the previous connection
        // Start to scan for patch and reconnect the long way
        logger.info("No known peripheral, scanning for the base with our serial number")
        // A scan has nothing outstanding that could still resolve the attempt the way a pending
        // connect does - and it stops finding anything the moment the app is backgrounded. So its
        // deadline is terminal, and it arms even when only `.untilResolved` waiters are on the
        // attempt, which would otherwise leave the scan running with nothing able to end it.
        attempt.deadlineIsTerminal = true
        armTimeout(attempt, seconds: .seconds(15))
        startScan { [weak self] result in
            guard let self else {
                return
            }

            switch result {
            case let .failure(error):
                self.logger.error("Error during scanning: \(error.localizedDescription)")
                self.manager.stopScan()

                if case let .invalidBluetoothState(state) = error {
                    self.finish(attempt, .bluetoothUnavailable(state: state))
                } else {
                    self.finish(attempt, .failedToFindDevice)
                }

            case let .success(peripheral, pumpSN, _, _):
                guard pumpSN == pumpSNState else {
                    // Other patch pump found. IGNORE
                    return
                }

                self.connect(peripheral: peripheral)
            }
        }
    }

    /// Arms the deadline for `attempt`, replacing any deadline already on it.
    /// The budget belongs to the callers, not to the connect.
    private func armTimeout(_ attempt: ConnectAttempt, seconds: TimeInterval) {
        attempt.timeout?.cancel()
        attempt.timeout = nil
        attempt.timeoutGeneration &+= 1
        let generation = attempt.timeoutGeneration

        let delay: TimeInterval
        if attempt.deadlineIsTerminal {
            // A watchdog on the attempt itself rather than on anyone's patience: the link is up, so a session flow that wedges has to fail it whether or not a caller is still waiting. Must not depend on waiters - the adopted-connection attempt has none that expire.
            delay = seconds
        } else if let next = attempt.nextDeadline(budget: seconds) {
            delay = next
        } else {
            // Nobody waiting on a budget: the attempt is only holding the pending connect, so there is no deadline to keep. A later joiner re-arms this.
            return
        }

        attempt.timeout = Task { [weak self, weak attempt] in
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                // Cancelled, because the attempt was reported before we woke
                return
            }

            guard let self else {
                return
            }

            managerQueue.async { [weak self, weak attempt] in
                // is this still the attempt in flight? Covers being superseded by a re-arm, and waking a moment before cancellation landed.
                guard let self, let attempt, self.attempt === attempt,
                      attempt.timeoutGeneration == generation
                else {
                    return
                }

                if self.manager.isScanning {
                    self.manager.stopScan()
                    self.scanCompletion = nil
                }

                // Keeping the attempt is only justified while a connect is genuinely
                // outstanding. A scan that turned up nothing leaves nothing in flight, so failing is
                // the only correct answer there - holding the attempt would park every later caller
                // on it with no event left that could ever resolve it.
                let connectPending = self.peripheral?.state == .connecting

                guard !attempt.deadlineIsTerminal, connectPending else {
                    self.logger.error("Failed to connect: Timeout reached...")
                    self.finish(attempt, .failedToConnectToDevice)
                    return
                }

                // Waiters are timed from when each one joined, so this hands back exactly those that
                // have spent their own budget. `Task.sleep` does not advance while iOS has the app
                // suspended, but the join timestamps are wall clock, so a caller that really did wait
                // through a suspension is reported rather than silently held longer.
                let expired = attempt.takeExpired(budget: seconds)
                if !expired.isEmpty {
                    self.logger
                        .warning(
                            "Connect still pending after \(Int(seconds))s, reporting \(expired.count) waiting caller(s)"
                        )

                    for completion in expired {
                        self.report(.failedToConnectToDevice, to: completion)
                    }
                }

                // Deliberately no finish and no scheduleReconnect: the connect was never cancelled
                // and is still the best chance of getting a link, especially in the background.
                self.armTimeout(attempt, seconds: seconds)
            }
        }
    }

    func write(_ packet: any MedtrumBasePacketProtocol, timeout: TimeInterval?) -> MedtrumWriteResult<Any> {
        // Only the lookup is serialised. writePacket blocks for up to `timeout` waiting for a response
        // that is delivered on managerQueue, so it must not be holding the queue while it waits.
        guard let peripheralManager = managerQueue.sync(execute: { self.peripheralManager }) else {
            return .failure(error: .noManager)
        }

        return peripheralManager.writePacket(packet, timeout: timeout)
    }

    func disconnect(force: Bool = false) {
        managerQueue.async {
            self.disconnectOnQueue(force: force)
        }
    }

    private func disconnectOnQueue(force: Bool) {
        // forcedDisconnect is set to true only here, normal disconnects should not abort the force disconnect
        if force {
            forcedDisconnect = true
        }

        // both .connected AND .connecting
        if let peripheral, peripheral.state != .disconnected {
            manager.cancelPeripheralConnection(peripheral)
        }

        if force {
            clearPeripheralOnQueue()
        }

        // No finish here on the non-forced path. Its only caller is a PeripheralManager whose flow
        // failed: that one has already reported its attempt with the real cause, and did so over a
        // live link, so any newer attempt is resolved by the didDisconnect this produces. Finishing
        // here would get in first and replace that cause with a generic connect failure.
    }

    /// Forgets the device entirely - used when the patch is deactivated and when the pump base is
    /// swapped for another one. It also drops the stored identifier, so the next connect has to
    /// find the base by scanning, which is fine: both of those are foreground activities.
    func clearPeripheral() {
        managerQueue.async {
            self.clearPeripheralOnQueue()
        }
    }

    private func clearPeripheralOnQueue(forgetIdentifier: Bool = true) {
        if manager.isScanning {
            manager.stopScan()
        }
        scanCompletion = nil

        pumpManager?.state.isConnected = false

        peripheral = nil
        // didDisconnectPeripheral returns early on a forced disconnect, so this is the only place
        // the forced path can invalidate the manager - releasing it is not enough, its auth/sync
        // worker holds its own reference and would keep writing to pumpManager.state.
        peripheralManager?.cleanup()
        peripheralManager = nil

        if forgetIdentifier, pumpManager?.state.peripheralIdentifier != nil {
            pumpManager?.state.peripheralIdentifier = nil
            pumpManager?.notifyStateDidChange()
        }

        if let attempt = attempt {
            finish(attempt, .failedToFindDevice)
        }

        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAttempts = 0
    }

    /// turning the radio off does not reliably deliver `didDisconnectPeripheral`
    private func teardownForUnusableRadio() {
        reconnectTask?.cancel()
        reconnectTask = nil

        if let pumpManager = pumpManager, pumpManager.state.isConnected {
            pumpManager.state.isConnected = false
            pumpManager.notifyStateDidChange()
        }

        if let peripheralManager = peripheralManager {
            logger.info("Radio is unusable, dropping the session")
            peripheralManager.cleanup()
            self.peripheralManager = nil
        }

        if let attempt = attempt {
            finish(attempt, .bluetoothUnavailable(state: manager.state))
        }
    }
}

extension BluetoothManager {
    /// Must be called on `managerQueue`.
    private func recordBluetoothState() {
        guard let pumpManager, pumpManager.state.bluetoothState != manager.state else {
            return
        }

        pumpManager.state.bluetoothState = manager.state
        pumpManager.notifyStateDidChange()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        logger.info("\(String(describing: central.state.rawValue))")

        recordBluetoothState()

        guard central.state == .poweredOn else {
            teardownForUnusableRadio()
<<<<<<< HEAD
=======

>>>>>>> 9a97d0f93328e494e8b3f13bb973a8572d5b3bab
            // CBPeripheral is invalid after a reset or when Bluetooth is unusable, need to retrieve it again
            if [.resetting, .unsupported, .unauthorized].contains(central.state) {
                clearPeripheralOnQueue(forgetIdentifier: false)
                pumpManager?.notifyStateDidChange()
            }
            return
        }

        reconnectAttempts = 0

        guard attempt == nil else {
            // Somebody is already connecting and owns the attempt. Installing ours over it would
            // strand that caller - they would never be called back at all.
            logger.info("Powered on while a connect attempt is in flight, leaving it be")
            return
        }

        if let peripheral = self.peripheral {
            logger.info("Reconnecting to restored state...")

            let attempt = ConnectAttempt({ [weak self] (error: MedtrumConnectError?) in
                if let error = error {
                    self?.logger.error("Failed to restore state: \(error)")
                } else {
                    self?.logger.info("Restored state!")
                }
            }, patience: .untilResolved)
            self.attempt = attempt

            // No deadline of its own: nothing is blocked on this, and the pending connect is what
            // reconnects us in the background. didConnect / didFailToConnect resolve it, and a real
            // caller joining re-arms a budget for itself.
            connect(peripheral: peripheral)
            return
        }

        if !isConnectedOnQueue, pumpManager?.state.pumpState.isRunning == true {
            ensureConnectedOnQueue({ error in
                if let error = error {
                    self.logger.error("Failed to auto reconnect on boot: \(error)")
                }
            }, patience: .untilResolved)
        }
    }

    func centralManager(
        _: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi _: NSNumber
    ) {
        guard let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String, !name.isEmpty, name == "MT" else {
            return
        }

        let manufacturerData = advertisementData[CBAdvertisementDataManufacturerDataKey]
        guard let manufacturerData = manufacturerData as? Data, manufacturerData.count >= 7 else {
            // Simulator bypass -> 200u
            scanCompletion?(
                .success(
                    peripheral: peripheral,
                    pumpSN: Data([0x28, 0xD8, 0x12, 0x4A]),
                    deviceType: 1,
                    version: 1
                )
            )
            // Simulator bypass -> 300u
            scanCompletion?(
                .success(
                    peripheral: peripheral,
                    pumpSN: Data([0x14, 0x16, 0xDF, 0x52]),
                    deviceType: 1,
                    version: 1
                )
            )
            return
        }

        // Index:
        // 0 & 1 -> Manufacturer ID
        // 2-5 -> PumpSN
        // 6 -> Device type
        // 7 -> Version
        scanCompletion?(
            .success(
                peripheral: peripheral,
                pumpSN: manufacturerData[2 ..< 6],
                deviceType: manufacturerData[6],
                version: manufacturerData[7]
            )
        )
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        logger.info("Connected to pump: \(peripheral.name ?? "<NO_NAME>")!")

        if forcedDisconnect {
            logger.info("Dropping a connection that landed after a forced disconnect")
            central.cancelPeripheralConnection(peripheral)
            return
        }

        guard isCurrent(peripheral) else {
            logger.info("Dropping a connection for a peripheral we are not driving")
            central.cancelPeripheralConnection(peripheral)
            return
        }

        // A real reconnect passes through didDisconnect first, which cleans the manager up - so a
        // ready session here means this callback is a duplicate.
        if peripheralManager?.isReady == true {
            logger.info("Ignoring duplicate didConnect - session already established")
            return
        }

        // This guard drops the link rather than just returning. `peripheral` is already set at this
        // point, so bailing out would leave a live peripheral with no PeripheralManager behind it:
        // the next ensureConnected reports "Already connect!" while every write fails with
        // .noManager, and nothing clears that until the link happens to drop on its own.
        guard let pumpManager = pumpManager else {
            logger.warning("No pumpManager...")
            disconnectOnQueue(force: true)
            return
        }

        // The attempt this belongs to already gave up - typically its deadline fired while the app
        // was suspended, in the same instant the link finally came up. Do not throw the connection
        // away: reconnecting to a known peripheral is the only thing that works while backgrounded,
        // and dropping it here strands us on the scan path, which does not. Nobody is waiting on
        // the result any more, so adopt it under an attempt of our own and finish the flow.
        let attempt: ConnectAttempt
        if let inFlight = self.attempt {
            attempt = inFlight
        } else {
            logger.info("No connectCompletion, adopting the connection anyway")

            attempt = ConnectAttempt({ [weak self] (error: MedtrumConnectError?) in
                if let error = error {
                    self?.logger.error("Failed to complete adopted connection: \(error)")
                } else {
                    self?.logger.info("Adopted connection is ready")
                }
            }, patience: .untilResolved)
            self.attempt = attempt
        }

        forcedDisconnect = false

        self.peripheral = peripheral

        peripheralManager?.cleanup()
        peripheralManager = PeripheralManager(peripheral, self, pumpManager) { [weak self, weak attempt] error in
            // Called from two queues: the CBPeripheralDelegate callbacks report discovery failures
            // on managerQueue, while the auth flow runs on a global worker and reports from there.
            // Land both on managerQueue, since that is where finish reads and clears the attempt.
            self?.managerQueue.async {
                guard let self, let attempt else {
                    return
                }

                self.finish(attempt, error)
            }
        }

        // The link is up but the flow is not done - auth, synchronize and subscribe still have to
        // run, and each of those is a writePacket with its own 30s timeout. Re-arm on a budget that
        // covers all of them, so a stalled flow still reports back instead of hanging the caller.
        attempt.deadlineIsTerminal = true
        armTimeout(attempt, seconds: .seconds(150))

        peripheral.discoverServices([CBUUID.SERVICE_UUID])
    }

    func centralManager(_ centralManager: CBCentralManager, willRestoreState dict: [String: Any]) {
        let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        guard !peripherals.isEmpty else {
            logger.warning("No restored peripherals!")
            return
        }

        // `pumpManager` is usually still nil here - see `identifierAtLaunch`.
        let knownIdentifier = pumpManager?.state.peripheralIdentifier ?? identifierAtLaunch

        for peripheral in peripherals {
            if peripheral.services?.first(where: { $0.uuid == CBUUID.SERVICE_UUID }) == nil {
                logger.warning("Couldnt restore state, since no service is available...")
                centralManager.cancelPeripheralConnection(peripheral)
                continue
            }

            guard peripheral.identifier == knownIdentifier else {
                logger.warning("Dropping restored peripheral \(peripheral.identifier): not our known base")
                centralManager.cancelPeripheralConnection(peripheral)
                continue
            }

            logger.info("Restored our known base \(peripheral.identifier)")
            self.peripheral = peripheral
        }
    }

    func centralManager(_: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        logger
            .info(
                "Device disconnected, name: \(peripheral.name ?? "<NO_NAME>"), error: \(error?.localizedDescription ?? "No error")"
            )

        guard isCurrent(peripheral) else {
            logger.info("Ignoring disconnect for a peripheral we are not driving")
            return
        }

        if forcedDisconnect {
            forcedDisconnect = false
            return
        }

        if let pumpManager = self.pumpManager {
            pumpManager.state.isConnected = false
            pumpManager.notifyStateDidChange()
        }

        if let peripheralManager = peripheralManager {
            peripheralManager.cleanup()
            self.peripheralManager = nil
        }

        if let attempt = attempt {
            logger.info("Disconnected during the connect sequence")
            finish(attempt, .failedToConnectToDevice)
        } else {
            scheduleReconnect()
        }
    }

    func centralManager(_: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        logger
            .info(
                "Device connect error, name: \(peripheral.name ?? "<NO_NAME>"), error: \(error?.localizedDescription ?? "No error")"
            )

        guard isCurrent(peripheral) else {
            logger.info("Ignoring connect error for a peripheral we are not driving")
            return
        }

        if let pumpManager = self.pumpManager {
            pumpManager.state.isConnected = false
            pumpManager.notifyStateDidChange()
        }

        // The attempt is over, so report it now. Leaving it to the timeout means the caller waits
        // out the full budget for a failure we already know about.
        if let attempt = attempt {
            finish(attempt, .failedToConnectToDevice)
        }
    }
}
