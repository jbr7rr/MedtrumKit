import Combine
import Foundation

public struct StoredPumpRecord: Identifiable, Equatable {
    public let id: Int
    public let fetchedAt: Date
    public let kind: String
    public let summary: String
    public let label: String?
    public let eventDate: Date?
    public let outcome: String?
}

public struct EmittedDose: Identifiable, Equatable {
    public let id = UUID()
    public let emittedAt: Date
    public let kind: String
    public let start: Date
    public let end: Date
    public let identity: String
    public let isMutable: Bool
    public let programmed: Double
    public let delivered: Double?

    public static func == (lhs: EmittedDose, rhs: EmittedDose) -> Bool {
        lhs.id == rhs.id
    }
}

public final class PumpRecordStore: ObservableObject {
    public enum Status: Equatable {
        case idle
        case syncing(sequence: Int, upTo: Int)
        case failed(String)
    }

    private static let capacity = 200

    private static let emittedCapacity = 200

    @Published public private(set) var records: [StoredPumpRecord] = []
    @Published public private(set) var emitted: [EmittedDose] = []
    @Published public private(set) var status: Status = .idle
    @Published public private(set) var lastSyncedAt: Date?
    @Published public private(set) var lastError: String?

    public init() {}

    func setStatus(_ status: Status) {
        onMain {
            self.status = status

            if case let .failed(message) = status {
                self.lastError = message
            }
        }
    }

    func finishedSync() {
        onMain {
            self.status = .idle
            self.lastSyncedAt = Date.now
        }
    }

    func store(_ record: StoredPumpRecord) {
        onMain {
            self.records.removeAll { $0.id == record.id }
            self.records.append(record)

            self.records.sort { $0.id > $1.id }

            if self.records.count > Self.capacity {
                self.records.removeLast(self.records.count - Self.capacity)
            }
        }
    }

    func store(emitted doses: [EmittedDose]) {
        guard !doses.isEmpty else {
            return
        }

        onMain {
            self.emitted.insert(contentsOf: doses, at: 0)

            if self.emitted.count > Self.emittedCapacity {
                self.emitted.removeLast(self.emitted.count - Self.emittedCapacity)
            }
        }
    }

    func clear() {
        onMain {
            self.records = []
            self.status = .idle
            self.lastSyncedAt = nil
            self.lastError = nil
        }
    }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }
}
