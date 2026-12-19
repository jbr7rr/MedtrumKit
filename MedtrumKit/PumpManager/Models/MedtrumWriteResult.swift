enum MedtrumWriteResult<T> {
    case success(data: T)
    case failure(error: MedtrumWriteError)
}

enum MedtrumWriteError: LocalizedError {
    case timeout
    case alreadyRunning
    case noData
    case invalidData
    case invalidResponse(code: UInt16)
    case noManager
    case noWriteCharacteristic
    case notConnected

    public var errorDescription: String {
        switch self {
        case .timeout:
            return "A command timeout is hit"
        case .alreadyRunning:
            return "A command is already running"
        case .noData:
            return "No data"
        case .invalidData:
            return "Invalid data received"
        case let .invalidResponse(code):
            return "Invalid response code: \(code)"
        case .noManager:
            return "No peripheral manager"
        case .noWriteCharacteristic:
            return "No write characteristic. Device might be disconnected"
        case .notConnected:
            return "The device is not connected"
        }
    }
}

enum MedtrumCommandOutcome: Equatable {
    case accepted
    case notSent
    case rejected
    case unknown

    init<T>(_ result: MedtrumWriteResult<T>) {
        switch result {
        case .success:
            self = .accepted
        case let .failure(error):
            self.init(error)
        }
    }

    init(_ error: MedtrumWriteError) {
        switch error {
        case .alreadyRunning,
             .noManager,
             .noWriteCharacteristic,
             .notConnected:
            self = .notSent
        case .invalidResponse:
            self = .rejected
        case .invalidData,
             .noData,
             .timeout:
            self = .unknown
        }
    }
}
