import Foundation

protocol PatchHistorySource: AnyObject {
    func historyRecords(forPatch patchId: UInt64) async -> [StoredRecord]
    func missingRecordSequences(forPatch patchId: UInt64) async -> [Int]
    func fillRecordHistory(limit: Int) async -> RecordHistoryFill
    func recordHistoryFilesForSharing() -> [URL]
}

extension MedtrumPumpManager: PatchHistorySource {}

@MainActor final class PatchHistoryViewModel: ObservableObject {
    struct Progress: Equatable {
        let asked: Int
        let missing: Int
    }

    let patchId: UInt64
    let isCurrentPatch: Bool

    @Published private(set) var records: [StoredRecord] = []
    @Published private(set) var missing: [Int] = []
    @Published private(set) var isLoaded = false
    @Published private(set) var progress: Progress?
    @Published private(set) var stopLine: String?
    @Published private(set) var isStopping = false
    @Published private(set) var shareURLs: [URL]?
    @Published private(set) var isPreparingShare = false

    let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()

    private let source: PatchHistorySource?
    private var fillTask: Task<Void, Never>?

    init(patchId: UInt64, isCurrentPatch: Bool, source: PatchHistorySource?) {
        self.patchId = patchId
        self.isCurrentPatch = isCurrentPatch
        self.source = source
    }

    var recordCount: Int {
        records.filter(\.isRecord).count
    }

    var unreadableCount: Int {
        records.count - recordCount
    }

    var countsLine: String {
        var line = String(
            localized: "\(recordCount) records · \(missing.count) missing",
            comment: "patch history: the records kept, and the numbers with none"
        )
        if unreadableCount > 0 {
            line += " · " + String(
                localized: "\(unreadableCount) could not be read",
                comment: "patch history: the numbers kept without their record"
            )
        }
        return line
    }

    var canReadMissing: Bool {
        isCurrentPatch && !missing.isEmpty && progress == nil
    }

    var progressLine: String? {
        guard let progress else {
            return nil
        }
        if isStopping {
            return String(localized: "Stopping…", comment: "patch history: a stopped fill finishing the page it reads")
        }
        return String(
            localized: "Reading… \(progress.asked) of \(progress.missing) missing",
            comment: "patch history: a fill of the missing records running"
        )
    }

    func load() async {
        guard let source else {
            isLoaded = true
            return
        }
        let records = await source.historyRecords(forPatch: patchId)
        let missing = await source.missingRecordSequences(forPatch: patchId)
        self.records = records
        self.missing = missing
        isLoaded = true
    }

    func readMissing() {
        guard canReadMissing, fillTask == nil else {
            return
        }
        progress = Progress(asked: 0, missing: missing.count)
        fillTask = Task { [weak self] in
            await self?.fill()
            self?.fillTask = nil
        }
    }

    func stopReading() {
        guard let fillTask, !fillTask.isCancelled else {
            return
        }
        fillTask.cancel()
        isStopping = true
    }

    func fill() async {
        defer {
            progress = nil
            isStopping = false
        }
        guard let source, isCurrentPatch else {
            return
        }
        stopLine = nil
        var asked = 0
        let missingAtStart = missing.count
        progress = Progress(asked: 0, missing: missingAtStart)

        while !Task.isCancelled {
            let page = await source.fillRecordHistory(limit: MedtrumPumpManager.recordHistoryPageSize)
            let pageAsked = page.read.count + page.notKept.count
            asked += pageAsked
            await load()

            guard page.stop == .limitReached, pageAsked > 0 else {
                stopLine = Self.line(for: page.stop)
                return
            }
            progress = Progress(asked: asked, missing: max(missingAtStart, asked + missing.count))
        }
    }

    static func line(for stop: RecordHistoryFill.Stop) -> String {
        switch stop {
        case .done,
             .limitReached:
            return String(localized: "Nothing more to read", comment: "patch history: the fill read every missing record")
        case .linkBusy:
            return String(
                localized: "The pump is busy — try again in a moment",
                comment: "patch history: the fill gave way to another command"
            )
        case .bolusRunning:
            return String(localized: "Not while a bolus is running", comment: "patch history: the fill stopped for a bolus")
        case .linkLost:
            return String(localized: "Lost the connection", comment: "patch history: the fill stopped as the link was lost")
        case .noSession,
             .sessionChanged:
            return String(localized: "The patch changed", comment: "patch history: the fill stopped as the patch changed")
        }
    }

    @discardableResult func prepareShare() async -> [URL] {
        guard let source else {
            shareURLs = []
            return []
        }
        isPreparingShare = true
        defer {
            isPreparingShare = false
        }
        let patchId = patchId
        let sendable = UncheckedSendable(source)
        let urls = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: sendable.value.recordHistoryFilesForSharing().filter {
                    PatchRecordHistory.patchId(ofFileNamed: $0.lastPathComponent) == patchId
                })
            }
        }
        shareURLs = urls
        return urls
    }
}
