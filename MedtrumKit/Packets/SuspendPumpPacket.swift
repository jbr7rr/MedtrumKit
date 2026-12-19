struct SuspendPumpResponse {}

class SuspendPumpPacket: MedtrumBasePacket, MedtrumBasePacketProtocol {
    typealias T = SuspendPumpResponse
    let commandType: UInt8 = CommandType.SUSPEND_PUMP
    let mimimumDataSize: Int = 0

    let duration: TimeInterval
    init(duration: TimeInterval) {
        self.duration = duration
    }

    func getRequestBytes() -> Data {
        Data([3, UInt8(duration.minutes)])
    }

    func parseResponse() -> SuspendPumpResponse {
        SuspendPumpResponse()
    }
}
