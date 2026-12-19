import Foundation
@testable import MedtrumKit
import XCTest

final class FakeMedtrumLink: MedtrumLink {
    enum Answer {
        case fragments([String])
        case timeout
        case failure(MedtrumWriteError)

        static func garbled(_ fragments: [String]) -> Answer {
            var corrupted = fragments
            if var first = corrupted.first.flatMap({ Data(hex: $0) }), let last = first.indices.last {
                first[last] ^= 0xFF
                corrupted[0] = first.hexEncodedString()
            }
            return .fragments(corrupted)
        }
    }

    struct Write {
        let packet: any MedtrumBasePacketProtocol
        let timeout: TimeInterval

        var commandType: UInt8 {
            packet.commandType
        }

        func encoded(sequence: UInt8) -> String {
            packet.encode(sequenceNumber: sequence).map { $0.hexEncodedString() }.joined()
        }
    }

    weak var pumpManager: MedtrumPumpManager? {
        didSet {
            guard pumpManager != nil, let work = lock.withLock({ () -> (() -> Void)? in
                defer { attachWork = nil }
                return attachWork
            }) else {
                return
            }
            work()
        }
    }

    let queue = DispatchQueue(label: "com.nightscout.MedtrumKitTests.fakeLink")

    private let lock = NSLock()
    private var answers: [UInt8: [Answer]] = [:]
    private var followUps: [UInt8: [() -> Void]] = [:]
    private var recordedWrites: [Write] = []
    private var requestedWrites: [UInt8] = []
    private var unscripted: [UInt8] = []
    private var disconnectRequests: [Bool] = []
    private var connectRequests = 0
    private var nextConnectError: MedtrumConnectError?
    private var timeoutWait: ((TimeInterval) -> Void)?
    private var attachWork: (() -> Void)?
    private let writer = LinkWriter()

    // MARK: Scripting

    func script(_ commandType: UInt8, _ answer: Answer) {
        script(commandType, answer, thenNotify: [])
    }

    func script(_ commandType: UInt8, fragments: String...) {
        script(commandType, .fragments(fragments))
    }

    func script(_ commandType: UInt8, _ fragments: [String]) {
        script(commandType, .fragments(fragments))
    }

    func script(_ commandType: UInt8, _ answer: Answer, thenNotify notifications: [String]) {
        script(commandType, answer) { [weak self] in
            notifications.forEach { self?.notify($0) }
        }
    }

    func script(_ commandType: UInt8, _ answer: Answer, then work: @escaping () -> Void) {
        lock.withLock {
            answers[commandType, default: []].append(answer)
            followUps[commandType, default: []].append(work)
        }
    }

    var connectError: MedtrumConnectError? {
        get { lock.withLock { nextConnectError } }
        set { lock.withLock { nextConnectError = newValue } }
    }

    var onTimeout: ((TimeInterval) -> Void)? {
        get { lock.withLock { timeoutWait } }
        set { lock.withLock { timeoutWait = newValue } }
    }

    var whenAttached: (() -> Void)? {
        get { lock.withLock { attachWork } }
        set { lock.withLock { attachWork = newValue } }
    }

    func holdWriter(until release: DispatchSemaphore) {
        let held = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { [writer] in
            _ = writer.exclusively(within: nil) { _ in
                held.signal()
                release.wait()
            }
        }
        held.wait()
    }

    // MARK: What happened

    var writes: [Write] {
        lock.withLock { recordedWrites }
    }

    var writtenCommands: [UInt8] {
        writes.map(\.commandType)
    }

    var requestedCommands: [UInt8] {
        lock.withLock { requestedWrites }
    }

    var unscriptedWrites: [UInt8] {
        lock.withLock { unscripted }
    }

    var unusedAnswers: Int {
        lock.withLock { answers.values.reduce(0) { $0 + $1.count } }
    }

    var connects: Int {
        lock.withLock { connectRequests }
    }

    var disconnects: [Bool] {
        lock.withLock { disconnectRequests }
    }

    // MARK: Statuses from the patch

    func notify(_ hex: String) {
        let packet = NotificationPacket()
        packet.totalData = Self.bytes(hex)

        guard packet.hasEnoughData else {
            XCTFail("Notification too short: \(hex)")
            return
        }

        deliver(packet.parseResponse(), duringReconnect: false, fullSync: false)
    }

    func deliverFullStatus(_ fragments: [String], duringReconnect: Bool = false) {
        let result = Self.result(of: SynchronizePacket(), decoding: fragments.map(Self.bytes))

        guard case let .success(data) = result, let response = data as? SynchronizePacketResponse else {
            XCTFail("Synchronize answer does not parse: \(result)")
            return
        }

        deliver(response, duringReconnect: duringReconnect, fullSync: true)
    }

    func deliverFullStatus(notification hex: String, duringReconnect: Bool) {
        let packet = NotificationPacket()
        packet.totalData = Self.bytes(hex)

        guard packet.hasEnoughData else {
            XCTFail("Notification too short: \(hex)")
            return
        }

        deliver(packet.parseResponse(), duringReconnect: duringReconnect, fullSync: true)
    }

    func onQueue(_ work: () -> Void) {
        queue.sync(execute: work)
    }

    private func deliver(_ response: SynchronizePacketResponse, duringReconnect: Bool, fullSync: Bool) {
        queue.sync {
            guard let pumpManager else {
                XCTFail("No pump manager to deliver a status to")
                return
            }

            var response = response
            response.receivedUptime += pumpManager.uptime() - TimeInterval.continuousUptime
            pumpManager.handleStatus(response, duringReconnect: duringReconnect, fullSync: fullSync)
        }
    }

    // MARK: MedtrumLink

    func ensureConnected(_ completion: @escaping (MedtrumConnectError?) -> Void) {
        let error = lock.withLock { () -> MedtrumConnectError? in
            connectRequests += 1
            return nextConnectError
        }

        completion(error)
    }

    func write(_ packet: any MedtrumBasePacketProtocol, timeout: TimeInterval?) -> MedtrumWriteResult<Any> {
        lock.withLock {
            requestedWrites.append(packet.commandType)
        }
        let written = writer.exclusively(within: timeout) { left in
            answer(packet, waitingFor: left)
        }
        guard let written else {
            return .failure(error: .timeout)
        }

        written.followUp()
        return written.result
    }

    private func answer(
        _ packet: any MedtrumBasePacketProtocol,
        waitingFor timeout: TimeInterval
    ) -> (result: MedtrumWriteResult<Any>, followUp: () -> Void) {
        let scripted = lock.withLock { () -> (answer: Answer, followUp: () -> Void)? in
            recordedWrites.append(Write(packet: packet, timeout: timeout))

            guard var queued = answers[packet.commandType], !queued.isEmpty else {
                unscripted.append(packet.commandType)
                return nil
            }

            let next = queued.removeFirst()
            answers[packet.commandType] = queued

            var followUp: () -> Void = {}
            if var pending = followUps[packet.commandType], !pending.isEmpty {
                followUp = pending.removeFirst()
                followUps[packet.commandType] = pending
            }
            return (next, followUp)
        }

        guard let scripted else {
            return (.failure(error: .timeout), {})
        }

        let result: MedtrumWriteResult<Any>
        switch scripted.answer {
        case let .fragments(fragments):
            result = Self.result(of: packet, decoding: fragments.map(Self.bytes))
        case .timeout:
            onTimeout?(timeout)
            result = .failure(error: .timeout)
        case let .failure(error):
            result = .failure(error: error)
        }

        return (result, scripted.followUp)
    }

    func disconnect(force: Bool) {
        lock.withLock {
            disconnectRequests.append(force)
        }
    }

    // MARK: Decoding

    static func result(of packet: any MedtrumBasePacketProtocol, decoding fragments: [Data]) -> MedtrumWriteResult<Any> {
        var packet = packet
        for fragment in fragments {
            packet.decode(fragment)
        }

        guard packet.isComplete else {
            return .failure(error: .timeout)
        }

        if packet.failed {
            return .failure(error: .invalidData)
        }

        if packet.responseCode != 0 {
            return .failure(error: .invalidResponse(code: packet.responseCode))
        }

        if !packet.hasEnoughData {
            return .failure(error: .invalidData)
        }

        return .success(data: packet.parseResponse())
    }

    static func bytes(_ hex: String) -> Data {
        guard !hex.isEmpty, let data = Data(hex: hex) else {
            preconditionFailure("Not a hex string: \(hex)")
        }

        return data
    }
}
