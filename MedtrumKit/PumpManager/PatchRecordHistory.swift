import Foundation

public struct StoredRecord: Identifiable, Equatable {
    public var id: Int { sequence }
    public let sequence: Int
    public let patchId: UInt64
    public let readAt: Date
    public let raw: Data
    public let outcome: String?
    public let kind: String
    public let summary: String
    public let label: String?
    public let eventDate: Date?
    public let isRecord: Bool
}

final class PatchRecordHistory: @unchecked Sendable {
    struct Line: Codable, Equatable {
        let sequence: Int
        let patchId: UInt64
        let readAt: Date
        let raw: String
        let outcome: String?
        var notKept: Bool?
    }

    static let historyReadOutcome = "history read"

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("medtrumkit")
            .appendingPathComponent("records")
    }

    private static let logger = MedtrumLogger(category: "RecordHistory")

    let directory: URL
    let coalesceDelay: TimeInterval

    let queue = DispatchQueue(label: "com.nightscout.MedtrumKit.recordHistory", qos: .utility)

    private let pendingLock = NSLock()
    private var pending: [(patch: UInt64, line: Line)] = []
    private var writeQueued = false

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    init(directory: URL = PatchRecordHistory.defaultDirectory, coalesceDelay: TimeInterval = 5) {
        self.directory = directory
        self.coalesceDelay = coalesceDelay
    }

    func fileURL(forPatch patchId: UInt64) -> URL {
        directory.appendingPathComponent("patch-\(patchId).jsonl")
    }

    // MARK: Writing

    func append(_ response: GetRecordResponse, patchId: UInt64, outcome: String?, readAt: Date = Date.now) {
        let line = Line(
            sequence: response.sequence,
            patchId: response.patchId,
            readAt: readAt,
            raw: response.raw.hexEncodedString(),
            outcome: outcome
        )
        enqueue(line, patchId: patchId)
    }

    private func enqueue(_ line: Line, patchId: UInt64) {
        let scheduleWrite = pendingLock.withLock { () -> Bool in
            pending.append((patchId, line))
            defer { writeQueued = true }
            return !writeQueued
        }
        if scheduleWrite {
            queue.asyncAfter(deadline: .now() + coalesceDelay) { [weak self] in
                self?.writePending()
            }
        }
    }

    func appendNotKept(sequence: Int, patchId: UInt64, raw: Data, outcome: String, readAt: Date = Date.now) {
        enqueue(
            Line(
                sequence: sequence,
                patchId: patchId & 0xFFFF,
                readAt: readAt,
                raw: raw.hexEncodedString(),
                outcome: outcome,
                notKept: true
            ),
            patchId: patchId
        )
    }

    func commit() {
        queue.async { [weak self] in
            self?.writePending()
        }
    }

    func flush() {
        queue.sync {
            writePending()
        }
    }

    private func writePending() {
        let lines = pendingLock.withLock { () -> [(patch: UInt64, line: Line)] in
            defer {
                pending = []
                writeQueued = false
            }
            return pending
        }
        guard !lines.isEmpty else {
            return
        }

        var byPatch: [UInt64: Data] = [:]
        var order: [UInt64] = []
        for (patch, line) in lines {
            guard let encoded = try? encoder.encode(line) else {
                Self.logger.error("Record history: record \(line.sequence) of patch \(patch) not encoded, dropped")
                continue
            }
            if byPatch[patch] == nil {
                order.append(patch)
            }
            byPatch[patch, default: Data()].append(encoded + Data([0x0A]))
        }

        for patch in order {
            guard let data = byPatch[patch] else {
                continue
            }
            do {
                try write(data, toFileOf: patch)
            } catch {
                let count = lines.filter { $0.patch == patch }.count
                Self.logger.error("Record history: \(count) record(s) of patch \(patch) not written: \(error.localizedDescription)")
            }
        }
    }

    private func write(_ data: Data, toFileOf patch: UInt64) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        let url = fileURL(forPatch: patch)
        guard fileManager.fileExists(atPath: url.path) else {
            try data.write(to: url)
            return
        }
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        if end > 0 {
            try handle.seek(toOffset: end - 1)
            let last = try handle.read(upToCount: 1)
            try handle.seekToEnd()
            if last != Data([0x0A]) {
                try handle.write(contentsOf: Data([0x0A]))
            }
        }
        try handle.write(contentsOf: data)
    }

    // MARK: Pruning

    func prune(keeping: Set<UInt64>) {
        queue.async { [weak self] in
            self?.writePending()
            self?.deleteFiles(except: keeping)
        }
    }

    private func deleteFiles(except keeping: Set<UInt64>) {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else {
            return
        }
        for name in names {
            guard let patch = Self.patchId(ofFileNamed: name), !keeping.contains(patch) else {
                continue
            }
            do {
                try fileManager.removeItem(at: directory.appendingPathComponent(name))
                Self.logger.info("Record history: the file of patch \(patch) deleted")
            } catch {
                Self.logger.error("Record history: the file of patch \(patch) not deleted: \(error.localizedDescription)")
            }
        }
    }

    static func patchId(ofFileNamed name: String) -> UInt64? {
        guard name.hasPrefix("patch-"), name.hasSuffix(".jsonl") else {
            return nil
        }
        return UInt64(name.dropFirst("patch-".count).dropLast(".jsonl".count))
    }

    // MARK: Reading

    func files(of patches: [UInt64]) -> [URL] {
        queue.sync {
            writePending()
            return patches.map(fileURL(forPatch:)).filter { FileManager.default.fileExists(atPath: $0.path) }
        }
    }

    func patchesWithFiles() -> [UInt64] {
        queue.sync {
            writePending()
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            return names.compactMap(Self.patchId(ofFileNamed:)).sorted(by: >)
        }
    }

    func records(forPatch patchId: UInt64) async -> [StoredRecord] {
        await onQueue { $0.loadRecords(forPatch: patchId) }
    }

    func missingSequences(forPatch patchId: UInt64, through: Int? = nil) async -> [Int] {
        await onQueue { $0.computeMissingSequences(forPatch: patchId, through: through) }
    }

    func missingSequencesNow(forPatch patchId: UInt64, through: Int? = nil) -> [Int] {
        queue.sync {
            computeMissingSequences(forPatch: patchId, through: through)
        }
    }

    private func computeMissingSequences(forPatch patchId: UInt64, through: Int?) -> [Int] {
        writePending()
        let known = Set(latestLines(forPatch: patchId).keys)
        let newest = max(through ?? 0, known.max() ?? 0)
        guard newest > 0 else {
            return []
        }
        return (1 ... newest).filter { !known.contains($0) }
    }

    private func loadRecords(forPatch patchId: UInt64) -> [StoredRecord] {
        writePending()
        return latestLines(forPatch: patchId).values
            .compactMap { line -> StoredRecord? in
                guard let raw = line.raw.isEmpty ? Data() : Self.bytes(ofHex: line.raw) else {
                    Self.logger.warning("Record history: record \(line.sequence) of patch \(patchId) is not hex, skipped")
                    return nil
                }
                let response = GetRecordPacket.decode(raw: raw)
                guard line.notKept != true, let response, response.sequence == line.sequence,
                      RecordSyncer.isSamePatch(response.patchId, patchId)
                else {
                    guard line.notKept == true || response != nil else {
                        Self.logger.warning("Record history: record \(line.sequence) of patch \(patchId) does not decode, skipped")
                        return nil
                    }
                    return StoredRecord(
                        sequence: line.sequence,
                        patchId: line.patchId,
                        readAt: line.readAt,
                        raw: raw,
                        outcome: line.outcome,
                        kind: "UNREADABLE",
                        summary: line.outcome ?? "not answered with its record",
                        label: nil,
                        eventDate: nil,
                        isRecord: false
                    )
                }
                let described = RecordSyncer.describe(response.record)
                return StoredRecord(
                    sequence: line.sequence,
                    patchId: line.patchId,
                    readAt: line.readAt,
                    raw: raw,
                    outcome: line.outcome,
                    kind: described.kind,
                    summary: described.summary,
                    label: described.label,
                    eventDate: described.eventDate,
                    isRecord: true
                )
            }
            .sorted { $0.sequence > $1.sequence }
    }

    private func latestLines(forPatch patchId: UInt64) -> [Int: Line] {
        guard let data = try? Data(contentsOf: fileURL(forPatch: patchId)) else {
            return [:]
        }
        var lines: [Int: Line] = [:]
        var corrupt = 0
        for slice in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            guard let line = try? decoder.decode(Line.self, from: Data(slice)) else {
                corrupt += 1
                continue
            }
            lines[line.sequence] = line
        }
        if corrupt > 0 {
            Self.logger.warning("Record history: \(corrupt) line(s) of the file of patch \(patchId) unreadable, skipped")
        }
        return lines
    }

    private static func bytes(ofHex hex: String) -> Data? {
        let digits = Array(hex.utf8)
        guard !digits.isEmpty, digits.count.isMultiple(of: 2) else {
            return nil
        }
        var bytes = Data(capacity: digits.count / 2)
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let byte = UInt8(String(decoding: digits[index ... index + 1], as: UTF8.self), radix: 16) else {
                return nil
            }
            bytes.append(byte)
        }
        return bytes
    }

    private func onQueue<T>(_ work: @escaping (PatchRecordHistory) -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: work(self))
            }
        }
    }
}
