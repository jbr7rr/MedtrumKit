struct CancelBolusPacketResponse {}

class CancelBolusPacket: MedtrumBasePacket, MedtrumBasePacketProtocol {
    typealias T = CancelBolusPacketResponse

    let commandType: UInt8 = CommandType.CANCEL_BOLUS
    let mimimumDataSize: Int = 0

    private let bolusType: UInt8 = 1

    func getRequestBytes() -> Data {
        Data([bolusType])
    }

    func parseResponse() -> CancelBolusPacketResponse {
        CancelBolusPacketResponse()
    }
}
