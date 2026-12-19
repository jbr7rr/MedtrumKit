let baseUnix: TimeInterval = .seconds(1_388_534_400)

extension Date {
    static func fromMedtrumSeconds(_ seconds: UInt64) -> Date {
        Date(timeIntervalSince1970: baseUnix + Double(seconds))
    }

    func toMedtrumSeconds() -> Data {
        let data = UInt64(timeIntervalSince1970 - baseUnix)
        return data.toData(length: 4)
    }
}
