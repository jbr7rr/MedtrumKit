import CoreBluetooth

protocol MedtrumLink: AnyObject {
    var pumpManager: MedtrumPumpManager? { get set }

    func ensureConnected(_ completion: @escaping (MedtrumConnectError?) -> Void)

    func write(_ packet: any MedtrumBasePacketProtocol, timeout: TimeInterval?) -> MedtrumWriteResult<Any>

    func disconnect(force: Bool)
}

extension MedtrumLink {
    func write(_ packet: any MedtrumBasePacketProtocol) -> MedtrumWriteResult<Any> {
        write(packet, timeout: nil)
    }
}

class BluetoothManager: NSObject, CBCentralManagerDelegate, MedtrumLink {
    public weak var pumpManager: MedtrumPumpManager? {
        didSet {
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

    public var isConnected: Bool {
        managerQueue.sync { isConnectedOnQueue }
    }

    private var isConnectedOnQueue: Bool {
        if let peripheral = peripheral, peripheral.state == .connected, peripheralManager?.isReady == true {
            return true
        }

        return false
    }

    deinit {
        logger.info("BluetoothManager deallocated")
    }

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

        forcedDisconnect = false

        self.peripheral = peripheral

        guard peripheral.state != .connecting else {
            logger.info("Connect already pending, waiting on it")
            return
        }

        logger.info("Connecting to \(peripheral)")
        manager.connect(peripheral)
    }

    private func isCurrent(_ candidate: CBPeripheral) -> Bool {
        candidate.identifier == peripheral?.identifier
    }

    func disconnect(ifCurrent candidate: PeripheralManager) {
        managerQueue.async {
            guard self.peripheralManager === candidate else {
                return
            }

            self.disconnectOnQueue(force: false)
        }
    }

    private func report(_ error: MedtrumConnectError?, to completion: @escaping (MedtrumConnectError?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            completion(error)
        }
    }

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

    private func scheduleReconnect() {
        guard peripheral != nil || pumpManager?.state.peripheralIdentifier != nil else {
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
        if let inFlight = attempt {
            logger.debug("EnsureConnected is already running, waiting on it")
            inFlight.addCompletion(completion, patience: patience)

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
            logger.info("Reconnecting to the peripheral of the previous connection")
            armTimeout(attempt, seconds: .seconds(15))
            connect(peripheral: peripheral)
            return
        }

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

        logger.info("No known peripheral, scanning for the base with our serial number")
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
                    return
                }

                self.connect(peripheral: peripheral)
            }
        }
    }

    private func armTimeout(_ attempt: ConnectAttempt, seconds: TimeInterval) {
        attempt.timeout?.cancel()
        attempt.timeout = nil
        attempt.timeoutGeneration &+= 1
        let generation = attempt.timeoutGeneration

        let delay: TimeInterval
        if attempt.deadlineIsTerminal {
            delay = seconds
        } else if let next = attempt.nextDeadline(budget: seconds) {
            delay = next
        } else {
            return
        }

        attempt.timeout = Task { [weak self, weak attempt] in
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return
            }

            guard let self else {
                return
            }

            managerQueue.async { [weak self, weak attempt] in
                guard let self, let attempt, self.attempt === attempt,
                      attempt.timeoutGeneration == generation
                else {
                    return
                }

                if self.manager.isScanning {
                    self.manager.stopScan()
                    self.scanCompletion = nil
                }

                let connectPending = self.peripheral?.state == .connecting

                guard !attempt.deadlineIsTerminal, connectPending else {
                    self.logger.error("Failed to connect: Timeout reached...")
                    self.finish(attempt, .failedToConnectToDevice)
                    return
                }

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

                self.armTimeout(attempt, seconds: seconds)
            }
        }
    }

    func write(_ packet: any MedtrumBasePacketProtocol, timeout: TimeInterval?) -> MedtrumWriteResult<Any> {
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
        if force {
            forcedDisconnect = true
        }

        if let peripheral, peripheral.state != .disconnected {
            manager.cancelPeripheralConnection(peripheral)
        }

        if force {
            clearPeripheralOnQueue()
        }
    }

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
            if [.resetting, .unsupported, .unauthorized].contains(central.state) {
                clearPeripheralOnQueue(forgetIdentifier: false)
                pumpManager?.notifyStateDidChange()
            }
            return
        }

        reconnectAttempts = 0

        guard attempt == nil else {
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
            scanCompletion?(
                .success(
                    peripheral: peripheral,
                    pumpSN: Data([0x28, 0xD8, 0x12, 0x4A]),
                    deviceType: 1,
                    version: 1
                )
            )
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

        if peripheralManager?.isReady == true {
            logger.info("Ignoring duplicate didConnect - session already established")
            return
        }

        guard let pumpManager = pumpManager else {
            logger.warning("No pumpManager...")
            disconnectOnQueue(force: true)
            return
        }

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
            self?.managerQueue.async {
                guard let self, let attempt else {
                    return
                }

                self.finish(attempt, error)
            }
        }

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

        if let attempt = attempt {
            finish(attempt, .failedToConnectToDevice)
        }
    }
}
