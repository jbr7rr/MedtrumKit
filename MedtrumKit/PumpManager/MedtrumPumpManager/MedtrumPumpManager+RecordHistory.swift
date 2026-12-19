import Foundation

public struct RecordHistoryFill: Equatable {
    public enum Stop: Equatable {
        /// Every record missing was asked for
        case done
        /// `limit` records asked for: the rest is for the next call
        case limitReached
        /// No session runs - or no history is kept
        case noSession
        /// A bolus runs: the link is its notifications'
        case bolusRunning
        /// A command holds the link - never waited for - or another operation, or the record sync, waits for it or runs:
        /// yielded to
        case linkBusy
        /// No answer, or no link
        case linkLost(String)
        /// The session ended, or the patch changed, as it read
        case sessionChanged
    }

    public let read: [Int]
    public let notKept: [Int]
    public let stop: Stop
}

extension MedtrumPumpManager {
    /// Records one fill asks for at most
    public static let recordHistoryPageSize = 20

    public func recordHistoryPatches() -> [UInt64] {
        guard let recordHistory else {
            return []
        }
        let current = currentHistoryPatch
        let previous = state.previousPatch.map { $0.patchId.toUInt64() }.flatMap { previous in
            previous != current && !recordHistory.files(of: [previous]).isEmpty ? previous : nil
        }
        return [current, previous].compactMap { $0 }
    }

    public func historyRecords(forPatch patchId: UInt64) async -> [StoredRecord] {
        await recordHistory?.records(forPatch: patchId) ?? []
    }

    public func missingRecordSequences(forPatch patchId: UInt64) async -> [Int] {
        let through = patchId == currentHistoryPatch ? state.syncedSequenceNumber : nil
        return await recordHistory?.missingSequences(forPatch: patchId, through: through) ?? []
    }

    public func fillRecordHistory(limit: Int = MedtrumPumpManager.recordHistoryPageSize) async -> RecordHistoryFill {
        guard currentHistoryPatch != nil else {
            return RecordHistoryFill(read: [], notKept: [], stop: .noSession)
        }
        return await withCheckedContinuation { continuation in
            link.ensureConnected { error in
                if let error {
                    continuation.resume(returning: RecordHistoryFill(read: [], notKept: [], stop: .linkLost(error.localizedDescription)))
                    return
                }
                let manager = UncheckedSendable(self)
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: manager.value.readMissingRecords(limit: limit))
                }
            }
        }
    }

    func readMissingRecords(limit: Int = MedtrumPumpManager.recordHistoryPageSize) -> RecordHistoryFill {
        guard let recordHistory, let patch = currentHistoryPatch else {
            return RecordHistoryFill(read: [], notKept: [], stop: .noSession)
        }
        let patchId = state.patchId
        let missing = recordHistory.missingSequencesNow(forPatch: patch, through: state.syncedSequenceNumber)
        guard !missing.isEmpty else {
            return RecordHistoryFill(read: [], notKept: [], stop: .done)
        }
        log.info("Record history: reading up to \(limit) of \(missing.count) record(s) missing of patch \(patch)")

        var read: [Int] = []
        var notKept: [Int] = []
        let stop = { (stop: RecordHistoryFill.Stop) -> RecordHistoryFill in
            recordHistory.commit()
            if stop != .done, stop != .limitReached {
                self.log.info("Record history: stopped after \(read.count) record(s) read - \(stop)")
            }
            return RecordHistoryFill(read: read, notKept: notKept, stop: stop)
        }

        for (index, sequence) in missing.reversed().enumerated() {
            guard index < limit else {
                return stop(.limitReached)
            }
            guard state.bolusDose == nil else {
                return stop(.bolusRunning)
            }
            guard state.patchId == patchId, !state.patchSessionEnded else {
                return stop(.sessionChanged)
            }
            guard !yieldsTheLink else {
                return stop(.linkBusy)
            }

            let result = withCommandLockIfFree { () -> RecordSyncer.ReadResult? in
                guard !isCommandActive, state.bolusDose == nil, !yieldsTheLink else {
                    return nil
                }
                return RecordSyncer.readOnce(sequence, patchId: patchId, pumpManager: self)
            }
            guard let result = result ?? nil else {
                return stop(state.bolusDose != nil ? .bolusRunning : .linkBusy)
            }
            guard state.patchId == patchId else {
                return stop(.sessionChanged)
            }

            switch result {
            case let .linkLost(error):
                return stop(.linkLost(error.errorDescription))

            case let .bad(problem):
                log.warning("Record history: record \(sequence) unreadable, not kept: \(problem)")
                recordHistory.appendNotKept(sequence: sequence, patchId: patch, raw: Data(), outcome: "unreadable: \(problem)")
                notKept.append(sequence)

            case let .record(response):
                guard response.sequence == sequence, RecordSyncer.isSamePatch(response.patchId, patch) else {
                    log.warning(
                        "Record history: record \(sequence) came back as \(response.sequence) of patch \(response.patchId), not kept"
                    )
                    recordHistory.appendNotKept(
                        sequence: sequence,
                        patchId: patch,
                        raw: response.raw,
                        outcome: "unreadable: answered as \(response.sequence) of patch \(response.patchId)"
                    )
                    notKept.append(sequence)
                    continue
                }
                recordHistory.append(response, patchId: patch, outcome: PatchRecordHistory.historyReadOutcome)
                read.append(sequence)
            }
        }
        return stop(.done)
    }

    public func recordHistoryFilesForSharing() -> [URL] {
        guard let recordHistory else {
            return []
        }
        let previous = state.previousPatch.map { $0.patchId.toUInt64() }
        return recordHistory.files(of: [currentHistoryPatch, previous].compactMap { $0 }.uniqued())
    }

    func pruneRecordHistory(replacing replaced: Data) {
        guard let recordHistory else {
            return
        }
        var keeping = Set<UInt64>()
        if !state.patchId.isEmpty {
            keeping.insert(state.patchId.toUInt64())
        }
        if !replaced.isEmpty {
            keeping.insert(replaced.toUInt64())
        } else if let previous = state.previousPatch, !previous.patchId.isEmpty {
            keeping.insert(previous.patchId.toUInt64())
        }
        guard !keeping.isEmpty else {
            log.info("Record history: no patch to keep the records of, no file deleted")
            return
        }
        recordHistory.prune(keeping: keeping)
    }

    private var yieldsTheLink: Bool {
        isLoopWaiting || RecordSyncer.isRunning
    }

    var currentHistoryPatch: UInt64? {
        guard recordHistory != nil, !state.patchId.isEmpty, !state.patchSessionEnded else {
            return nil
        }
        return state.patchId.toUInt64()
    }
}

struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value

    init(_ value: Value) {
        self.value = value
    }
}

private extension Array where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
