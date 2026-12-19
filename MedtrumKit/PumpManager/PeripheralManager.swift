import CoreBluetooth

class PeripheralManager: NSObject {
    private let log = MedtrumLogger(category: "PeripheralManager")

    private let peripheral: CBPeripheral
    private weak var bluetoothManager: BluetoothManager?
    private weak var pumpManager: MedtrumPumpManager?
    private var completion: ((MedtrumConnectError?) -> Void)?

    private var readCharacteristic: CBCharacteristic?
    private var writeCharacteristic: CBCharacteristic?

    private var writeSequence: UInt8 = 0

    private let stateLock = NSLock()

    private var currentPacket: (any MedtrumBasePacketProtocol)?
    private var currentSequence: UInt8 = 0
    private var writeQueue: MedtrumKitDispatchGroup?
    private var writeResponse: MedtrumWriteResult<Any>?
    private var isInvalidated = false
    private var isReadyStorage = false

    private let writer = LinkWriter()

    private var isFullSyncInFlight = false

    public init(
        _ peripheral: CBPeripheral,
        _ bluetoothManager: BluetoothManager,
        _ pumpManager: MedtrumPumpManager,
        _ completion: @escaping (MedtrumConnectError?) -> Void
    ) {
        self.peripheral = peripheral
        self.bluetoothManager = bluetoothManager
        self.pumpManager = pumpManager
        self.completion = completion

        super.init()

        peripheral.delegate = self
    }

    func cleanup() {
        stateLock.lock()
        isInvalidated = true
        let queue = writeQueue
        writeQueue = nil
        currentPacket = nil
        stateLock.unlock()

        queue?.leave()
    }

    private func failConnect(_ error: MedtrumConnectError) {
        completion?(error)
        bluetoothManager?.disconnect(ifCurrent: self)
    }

    var isReady: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isReadyStorage
    }

    private var isInvalidatedLocked: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isInvalidated
    }

    /// How long a command waits for its answer, unless its caller has less time
    static let writeTimeout: TimeInterval = 30

    func writePacket(_ packet: any MedtrumBasePacketProtocol, timeout: TimeInterval? = nil) -> MedtrumWriteResult<Any> {
        guard let characteristic = writeCharacteristic else {
            log.error("No write characteristic found... Device might be disconnected...")
            return .failure(error: .noWriteCharacteristic)
        }

        let result = writer.exclusively(within: timeout) { left in
            writeExclusively(packet, to: characteristic, timeout: left)
        }
        guard let result else {
            log.warning("The link was busy with another write for all of \(timeout ?? 0) s, not writing")
            return .failure(error: .timeout)
        }

        return result
    }

    private func writeExclusively(
        _ packet: any MedtrumBasePacketProtocol,
        to characteristic: CBCharacteristic,
        timeout: TimeInterval
    ) -> MedtrumWriteResult<Any> {
        guard peripheral.state == .connected else {
            log.error("The peripheral is not connected (state \(peripheral.state.rawValue)), not writing")
            return .failure(error: .notConnected)
        }

        let writeQ = MedtrumKitDispatchGroup()
        writeQ.enter()

        stateLock.lock()
        guard !isInvalidated else {
            stateLock.unlock()
            writeQ.leave()
            return .failure(error: .noManager)
        }
        writeQueue = writeQ
        currentPacket = packet
        currentSequence = writeSequence
        stateLock.unlock()

        let packages = packet.encode(sequenceNumber: writeSequence)
        writeSequence = UInt8(writeSequence + 1)
        if writeSequence >= 254 {
            writeSequence = 0
        }

        for package in packages {
            log.debug("Writing data: \(package.hexEncodedString())")
            peripheral.writeValue(package, for: characteristic, type: .withResponse)
        }

        _ = writeQ.wait(timeout: .now() + max(0, timeout))

        stateLock.lock()
        let response = writeResponse
        writeQueue = nil
        currentPacket = nil
        writeResponse = nil
        stateLock.unlock()

        guard let response = response else {
            log.warning("Timeout has been reached...")
            return .failure(error: .timeout)
        }

        return response
    }
}

final class LinkWriter {
    private let semaphore = DispatchSemaphore(value: 1)

    func exclusively<T>(within timeout: TimeInterval?, _ body: (_ left: TimeInterval) -> T) -> T? {
        guard let timeout else {
            semaphore.wait()
            defer { semaphore.signal() }
            return body(PeripheralManager.writeTimeout)
        }

        let deadline = Date.now.addingTimeInterval(timeout)
        guard semaphore.wait(timeout: .now() + max(0, timeout)) == .success else {
            return nil
        }
        defer { semaphore.signal() }
        return body(max(0, deadline.timeIntervalSinceNow))
    }
}

extension PeripheralManager {
    private func doAuthorize(useBackupToken: Bool = false) {
        guard let pumpManager else {
            return
        }

        let token = !useBackupToken ? pumpManager.state.sessionToken : pumpManager.state.backupSessionToken
        let authData = writePacket(
            AuthorizePacket(pumpSN: pumpManager.state.pumpSN, sessionToken: token)
        )

        switch authData {
        case let .failure(error):
            if !useBackupToken {
                log.warning("Failed to complete authorization flow, falling back to backup token")
                doAuthorize(useBackupToken: true)
                return
            }

            log.error("Failed to complete authorization flow: \(error.localizedDescription)")
            failConnect(.failedToCompleteAuthorizationFlow(localizedError: error.localizedDescription))

        case let .success(data):
            guard let authResponse = data as? AuthorizeResponse else {
                log.error("Failed to complete authorization flow: invalid response")
                failConnect(.failedToCompleteAuthorizationFlow(localizedError: "invalid response"))
                return
            }

            pumpManager.state.deviceType = authResponse.deviceType
            pumpManager.state.swVersion = authResponse.swVersion

            synchronize()
        }
    }

    private func synchronize() {
        let syncData = writePacket(SynchronizePacket())

        switch syncData {
        case let .failure(error):
            log.error("Failed to synchronize: \(error.localizedDescription)")
            failConnect(.failedToCompleteAuthorizationFlow(localizedError: error.localizedDescription))

        case let .success(data):
            guard let syncResponse = data as? SynchronizePacketResponse else {
                log.error("Failed to Synchronize packet: invalid response")
                failConnect(.failedToCompleteAuthorizationFlow(localizedError: "invalid response"))
                return
            }

            parseStateUpdate(syncResponse, duringReconnect: true, fullSync: true)
            subscribe()
        }
    }

    private func subscribe() {
        let subscribeData = writePacket(SubscribePacket())

        switch subscribeData {
        case let .failure(error):
            log.error("Failed to subscribe: \(error.localizedDescription)")
            failConnect(.failedToCompleteAuthorizationFlow(localizedError: error.localizedDescription))

        case .success:
            guard !isInvalidatedLocked else {
                return
            }

            log.info("Connected to pump!")

            stateLock.lock()
            isReadyStorage = true
            stateLock.unlock()

            pumpManager?.state.isConnected = true
            pumpManager?.notifyStateDidChange()
            completion?(nil)
        }
    }

    private func parseStateUpdate(_ syncResponse: SynchronizePacketResponse, duringReconnect: Bool, fullSync: Bool) {
        guard let pumpManager else {
            return
        }

        guard !isInvalidatedLocked else {
            return
        }

        do {
            log.info("State update: \(String(data: try JSONEncoder().encode(syncResponse), encoding: .utf8) ?? "")")
        } catch {
            log.warning("State update: Failed to encode JSON - \(error)")
        }

        pumpManager.handleStatus(syncResponse, duringReconnect: duringReconnect, fullSync: fullSync)
    }
}

extension PeripheralManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error = error {
            log.error("\(error.localizedDescription)")
            failConnect(.failedToDiscoverServices(localizedError: error.localizedDescription))
            return
        }

        let service = peripheral.services?.first(where: { $0.uuid == CBUUID.SERVICE_UUID })
        guard let service = service else {
            let localizedError = "No Medtrum service found - " +
                (peripheral.services?.map(\.uuid.uuidString).joined(separator: ", ") ?? "No services discovered")
            log.error(localizedError)
            failConnect(.failedToDiscoverServices(localizedError: localizedError))
            return
        }

        peripheral.discoverCharacteristics([CBUUID.READ_UUID, CBUUID.WRITE_UUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error = error {
            log.error("\(error.localizedDescription)")
            failConnect(.failedToDiscoverCharacteristics(localizedError: error.localizedDescription))
            return
        }

        readCharacteristic = service.characteristics?.first(where: { $0.uuid == CBUUID.READ_UUID })
        writeCharacteristic = service.characteristics?.first(where: { $0.uuid == CBUUID.WRITE_UUID })

        guard readCharacteristic != nil, writeCharacteristic != nil else {
            let localizedError = "Failed to discover read, write or config characteristic - " +
                (service.characteristics?.map(\.uuid.uuidString).joined(separator: ", ") ?? "No characteristics discovered")

            log.error(localizedError)
            failConnect(.failedToDiscoverCharacteristics(localizedError: localizedError))
            return
        }

        service.characteristics?.forEach { characteristic in
            guard characteristic.properties.contains(.notify) || characteristic.properties.contains(.indicate) else {
                return
            }

            self.log.debug("Enable notify for: \(characteristic.uuid.uuidString)")
            peripheral.setNotifyValue(true, for: characteristic)
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else {
                return
            }

            self.log.debug("Notify enabled and ready to start auth flow!")
            doAuthorize()
        }
    }

    func peripheral(_: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            log.error("Got error from didUpdateValueFor: \(error.localizedDescription)")
            if let connectCompletion = completion {
                connectCompletion(.failedToEnableNotify(localizedError: error.localizedDescription))
            }
            return
        }

        guard let data = characteristic.value, !data.isEmpty else {
            log.warning(
                "No usable data in didUpdateValueFor - characteristic: \(characteristic.uuid.uuidString), " +
                    "data: \(characteristic.value?.hexEncodedString() ?? "nil")"
            )
            return
        }

        if characteristic.uuid == CBUUID.READ_UUID {
            handleHeartbeat(data: data)

            considerFullSync()
            return
        }

        log.debug("Got data: \(data.hexEncodedString())")

        stateLock.lock()
        let sequence = currentSequence
        let pending = currentPacket
        stateLock.unlock()

        guard var packet = pending else {
            log.warning("No packet available...")
            return
        }

        if data.count > 2, data[2] != sequence {
            log.warning("Ignoring response for sequence \(data[2]), waiting on \(sequence)")
            return
        }

        packet.decode(data)

        stateLock.lock()
        guard currentSequence == sequence, writeQueue != nil else {
            stateLock.unlock()
            log.warning("Discarding response for sequence \(sequence), no longer the current command")
            return
        }
        currentPacket = packet
        stateLock.unlock()

        guard packet.isComplete else {
            log.debug("Waiting for more data...")
            return
        }

        if packet.responseCode == 16384 {
            log.debug("Skipping this message - data: \(packet.totalData.hexEncodedString())")
            return
        }

        let response: MedtrumWriteResult<Any>
        if packet.failed {
            log.error("Failed to parse message, either wrong command type or CRC check failed...")
            response = .failure(error: .invalidData)
        } else if packet.responseCode != 0 {
            log.error("Invalid responseCode: \(packet.responseCode)")
            response = .failure(error: .invalidResponse(code: packet.responseCode))
        } else if !packet.hasEnoughData {
            let message =
                "Packet has too little data - expected: \(packet.mimimumDataSize), data: \(packet.totalData.hexEncodedString())"
            log.error(message)

            response = .failure(error: .invalidData)
        } else {
            response = .success(data: packet.parseResponse())
        }

        stateLock.lock()
        guard currentSequence == sequence, let writeCallback = writeQueue else {
            stateLock.unlock()
            return
        }
        writeResponse = response
        writeQueue = nil
        currentPacket = nil
        stateLock.unlock()

        writeCallback.leave()
    }

    private func handleHeartbeat(data: Data) {
        log.debug("READ -> Got data: \(data.hexEncodedString())")

        let packet = NotificationPacket()
        packet.totalData = data

        guard packet.hasEnoughData else {
            log.error("Heartbeat notification too short to parse: \(data.hexEncodedString())")
            return
        }

        parseStateUpdate(packet.parseResponse(), duringReconnect: false, fullSync: false)
    }

    private func considerFullSync() {
        guard let pumpManager, let sync = pumpManager.heartbeatSync() else {
            return
        }
        let isFullSyncDue = sync == .full

        stateLock.lock()
        guard !isFullSyncInFlight else {
            stateLock.unlock()
            return
        }
        isFullSyncInFlight = true
        stateLock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else {
                return
            }
            defer {
                self.stateLock.lock()
                self.isFullSyncInFlight = false
                self.stateLock.unlock()
            }

            if isFullSyncDue {
                guard let response = self.pumpManager?.betweenCommands({ self.writePacket(SynchronizePacket()) }) else {
                    return
                }
                switch response {
                case let .failure(error):
                    self.log.error("Failed to get synchronize: \(error.localizedDescription)")
                    return

                case let .success(data):
                    guard let syncResponse = data as? SynchronizePacketResponse else {
                        self.log.error("Failed to Synchronize packet: invalid response")
                        return
                    }

                    self.parseStateUpdate(syncResponse, duringReconnect: false, fullSync: true)
                }
            }

            guard let pumpManager = self.pumpManager, !self.isInvalidatedLocked else {
                return
            }

            if isFullSyncDue {
                StateSyncer.fetchPatchTimeIfStale(pumpManager: pumpManager)
            }

            RecordSyncer.syncRecords(pumpManager: pumpManager, trigger: isFullSyncDue ? .fullSync : .awaitingDoses)
        }
    }
}
