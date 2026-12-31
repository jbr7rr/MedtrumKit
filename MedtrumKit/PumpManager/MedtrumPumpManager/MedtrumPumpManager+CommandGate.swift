import LoopKit

public extension MedtrumPumpManager {
    internal func handOverState(before action: String) {
        guard handOverState(until: .now() + Self.stateHandOverTimeout) else {
            log.warning("The host did not take the state within \(Int(Self.stateHandOverTimeout)) s, \(action) anyway")
            return
        }
    }

    internal func handOverState(until deadline: DispatchTime) -> Bool {
        let handedOver = DispatchSemaphore(value: 0)
        pumpDelegate.notify { delegate in
            await delegate?.pumpManagerDidUpdateState(self)
            handedOver.signal()
        }
        return handedOver.wait(timeout: deadline) == .success
    }

    internal func handOverPendingDose(_ dose: String, until deadline: DispatchTime, orElse notWritten: () -> Void) -> Bool {
        let start = DispatchTime.now()
        let waits = deadline > start ? Double(deadline.uptimeNanoseconds - start.uptimeNanoseconds) / 1e9 : 0
        if handOverState(until: deadline) {
            return true
        }
        return doseReportLock.withLock { () -> Bool in
            guard pendingDoseHandedOut else {
                notWritten()
                return false
            }
            log.warning(
                "The host did not take the state within \(Int(waits.rounded())) s, but read it with \(dose) pending - " +
                    "saving it: written"
            )
            return true
        }
    }

    /// How long a command waits for the host to take the state before it reads records, or fails a bolus or a temp basal
    internal static let stateHandOverTimeout: TimeInterval = 3

    internal func ensureConnectedAndActive(isCommand: Bool = true, _ completion: @escaping (MedtrumConnectError?) -> Void) {
        guard !state.pumpState.isSetup else {
            log.warning("No active patch, failing immediately")
            completion(.noActivePatch)
            return
        }

        guard !isCommand || !state.patchSessionEnded else {
            log.warning("No patch session runs, failing immediately: \(state.pumpState.description)")
            completion(.noActivePatch)
            return
        }

        let command = isCommand ? beginCommand() : nil

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else {
                completion(.failedToFindDevice)
                return
            }

            self.link.ensureConnected { error in
                if let command {
                    self.commandConnected(command)
                }

                defer {
                    if let command {
                        self.endCommand(command)
                    }
                }

                guard isCommand, error == nil else {
                    completion(error)
                    return
                }

                guard self.withCommandLock({
                    guard !self.state.patchSessionEnded else {
                        self.log.warning("The patch session ended before the command went out, failing it")
                        completion(.noActivePatch)
                        return
                    }
                    completion(error)
                }) else {
                    completion(.failedToConnectToDevice)
                    return
                }
            }
        }
    }

    @discardableResult internal func withCommandLock(waits: Bool = true, _ body: () -> Void) -> Bool {
        guard lockCommandLock(waits: waits) else {
            return false
        }
        defer { commandLock.unlock() }

        body()
        return true
    }

    internal func lockCommandLock(waits: Bool = true) -> Bool {
        let lock = { self.commandLock.lock(before: Date.now.addingTimeInterval(Self.commandActivityTimeout)) }
        guard waits ? whileTheLoopWaits(lock) : lock() else {
            log.error("Another operation has held the patch for \(Int(Self.commandActivityTimeout / 60)) min, giving up")
            return false
        }
        return true
    }

    internal func withCommandLockIfFree<T>(_ body: () -> T) -> T? {
        guard commandLock.try() else {
            return nil
        }
        defer { commandLock.unlock() }

        return body()
    }

    internal func betweenCommands<T>(_ write: () -> T) -> T? {
        guard lockCommandLock() else {
            return nil
        }
        defer { commandLock.unlock() }

        return write()
    }

    private func beginCommand() -> UUID {
        let command = UUID()
        let startedAt = Date.now
        activeCommands.mutate { commands in
            commands = commands.filter { startedAt.timeIntervalSince($0.value) < Self.commandActivityTimeout }
            commands[command] = startedAt
        }
        return command
    }

    private func commandConnected(_ command: UUID) {
        let connectedAt = Date.now
        activeCommands.mutate { commands in
            commands[command] = connectedAt
        }
    }

    private func endCommand(_ command: UUID) {
        activeCommands.mutate { commands in
            commands[command] = nil
        }
        lastCommandEndedAt.value = now()
    }

    internal func isRightAfterACommand(at checkedAt: Date) -> Bool {
        let age = checkedAt.timeIntervalSince(lastCommandEndedAt.value)
        return age >= 0 && age < openTempBasalEndReadDelay
    }

    internal var isCommandActive: Bool {
        let checkedAt = Date.now
        return activeCommands.value.contains { checkedAt.timeIntervalSince($0.value) < Self.commandActivityTimeout }
    }

    internal func handlePumpDelegateError(method: String, _ error: Error, _ function: String = #function, _ line: Int = #line) {
        let logLine = "Received pump delegate error in \(method): \(error) at \(function):\(line)"
        log.error(logLine)
        logDeviceCommunication(logLine, type: .error)
    }

    internal func logDeviceCommunication(_ message: String, type: DeviceLogEntryType = .send) {
        pumpManagerDelegate?.deviceManager(
            self,
            logEventForDeviceIdentifier: logDeviceIdentifier,
            type: type,
            message: message,
            completion: nil
        )
    }

    internal var isLoopWaiting: Bool {
        let checkedAt = Date.now
        var expired = 0
        let waits = loopWaits.mutate { waits in
            let before = waits.count
            waits = waits.filter { checkedAt.timeIntervalSince($0.value) < Self.loopWaitExpiry }
            expired = before - waits.count
        }
        if expired > 0 {
            log.warning("\(expired) wait(s) for the link not over within \(Int(Self.loopWaitExpiry)) s, no longer counted")
        }
        return !waits.isEmpty
    }

    internal static var loopWaitExpiry: TimeInterval = commandActivityTimeout

    internal func whileTheLoopWaits<T>(_ body: () -> T) -> T {
        let waiting = loopBeginsWaiting()
        defer { loopWaits.mutate { $0[waiting] = nil } }
        return body()
    }

    internal func loopBeginsWaiting() -> UUID {
        let waiting = UUID()
        let beganAt = Date.now
        loopWaits.mutate { $0[waiting] = beganAt }
        return waiting
    }

    internal func loopHearsBack(_ waiting: UUID, _ date: Date?, _ completion: ((Date?) -> Void)?) {
        loopWaits.mutate { $0[waiting] = nil }
        completion?(date)
    }
}
