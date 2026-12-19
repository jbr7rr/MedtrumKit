import Foundation
import LoopKit
@testable import MedtrumKit

struct LoopOrderingChecker {
    static let iAPSRules: Set<Int> = [7, 8]

    struct Violation: CustomStringConvertible {
        let batch: Int
        let rule: Int
        let message: String

        var description: String {
            "batch \(batch), rule \(rule): \(message)"
        }
    }

    struct Batch {
        let events: [NewPumpEvent]
        let replacePendingEvents: Bool
        let stored: Bool

        init(events: [NewPumpEvent], replacePendingEvents: Bool = true, stored: Bool = true) {
            self.events = events
            self.replacePendingEvents = replacePendingEvents
            self.stored = stored
        }
    }

    private var held: [Data: DoseEntry] = [:]
    private var mutableEnds: [Data: Date] = [:]
    private var checked = 0
    private var watermark = LoopWatermark()
    private var mutableDurations: [Data: TimeInterval] = [:]
    private var told: Set<String> = []
    private var suspends: [Data: Date] = [:]
    private var resumes: [Data: Date] = [:]

    private(set) var violations: [Violation] = []

    static func violations(in batches: [Batch], suspendedSince: Date? = nil, delivering: Bool? = nil) -> [Violation] {
        var checker = LoopOrderingChecker()
        if let suspendedSince {
            checker.suspends[NewPumpEvent.suspend(dose: DoseEntry(suspendDate: suspendedSince)).raw] = stored(suspendedSince)
        }
        batches.forEach { checker.apply($0) }
        if let delivering {
            checker.finish(delivering: delivering)
        }
        return checker.violations
    }

    mutating func finish(delivering: Bool) {
        guard delivering, let open = Self.oref0Pairing(suspends: Array(suspends.values), resumes: Array(resumes.values)).open else {
            return
        }
        fail(
            8,
            "the suspend of \(open) is stored with no resume after it, the patch delivering: iAPS takes it to run to now, " +
                "and zeroes every temp basal after it"
        )
    }

    mutating func apply(_ batch: Batch) {
        defer { checked += 1 }
        guard batch.stored else {
            return
        }

        let doses = batch.events.compactMap { event in event.dose.map { (raw: event.raw, dose: $0) } }

        for dose in watermark.store(batch.events, replacePendingEvents: batch.replacePendingEvents) {
            fail(
                6,
                "the \(dose.type) of \(dose.startDate), new to the host, starts before Loop's watermark: never stored"
            )
        }
        for start in watermark.mutableBehind {
            fail(6, "the mutable dose of \(start) the host holds starts before Loop's watermark \(watermark.date ?? start): lost")
        }

        if batch.replacePendingEvents {
            let carried = Set(doses.map(\.raw))
            for (raw, dose) in held where dose.isMutable && dose.type == .tempBasal && !carried.contains(raw) {
                fail(4, "a replacing batch leaves out the mutable temp basal of \(dose.startDate): the host drops it")
            }
            held = held.filter { !$0.value.isMutable }
        }

        for (raw, dose) in doses {
            if let stored = held[raw], !stored.isMutable {
                continue
            }
            held[raw] = dose
            if dose.type == .tempBasal, dose.isMutable {
                mutableDurations[raw] = max(mutableDurations[raw] ?? 0, dose.endDate.timeIntervalSince(dose.startDate))
            }
            if dose.type == .tempBasal, dose.isMutable,
               doses.contains(where: { $0.dose.type == .tempBasal && $0.dose.startDate == dose.endDate })
            {
                mutableEnds[raw] = dose.endDate
            }
        }

        checkWatermark()
        checkAlignment()
        checkResumes(doses)
    }

    static func stored(_ date: Date) -> Date {
        Date(timeIntervalSinceReferenceDate: date.timeIntervalSinceReferenceDate.rounded(.down))
    }

    static func oref0Pairing(suspends: [Date], resumes: [Date]) -> (paired: [(suspend: Date, resume: Date)], open: Date?, unpaired: [Date]) {
        let suspends = suspends.sorted()
        let resumes = resumes.sorted()
        var paired: [(suspend: Date, resume: Date)] = []
        var used = Set<Int>()
        var next = 0
        for suspend in suspends {
            while next < resumes.count, !(resumes[next] > suspend) {
                next += 1
            }
            guard next < resumes.count else {
                return (paired, suspend, resumes.indices.filter { !used.contains($0) }.map { resumes[$0] })
            }
            paired.append((suspend, resumes[next]))
            used.insert(next)
        }
        return (paired, nil, resumes.indices.filter { !used.contains($0) }.map { resumes[$0] })
    }

    private mutating func checkResumes(_ doses: [(raw: Data, dose: DoseEntry)]) {
        for (raw, dose) in doses {
            switch dose.type {
            case .suspend:
                suspends[raw] = Self.stored(dose.startDate)
            case .resume:
                resumes[raw] = Self.stored(dose.startDate)
            default:
                break
            }
        }
        let suspends = Array(self.suspends.values).sorted()
        let resumes = Array(self.resumes.values).sorted()
        guard !resumes.isEmpty else {
            return
        }

        let pairing = Self.oref0Pairing(suspends: suspends, resumes: resumes)
        if let first = resumes.first, suspends.first.map({ first < $0 }) ?? true {
            fail(
                7,
                "the resume of \(first) is stored with no suspend before it: iAPS takes the patch suspended since before its " +
                    "history, and zeroes the basal before the resume"
            )
        }
        for resume in pairing.unpaired where suspends.first.map({ $0 <= resume }) ?? false {
            fail(
                7,
                "the resume of \(resume) is paired with no suspend - in its suspend's second, as iAPS stores them: that " +
                    "suspend is paired with a later resume, or left open"
            )
        }
        for (index, pair) in pairing.paired.enumerated() where index + 1 < suspends.count && pair.resume > suspends[index + 1] {
            fail(
                7,
                "the suspend of \(pair.suspend) is paired with the resume of \(pair.resume), past the next suspend of " +
                    "\(suspends[index + 1]): what was delivered between them zeroed"
            )
        }
    }

    private mutating func fail(_ rule: Int, _ message: String) {
        guard told.insert("\(rule) \(message)").inserted else {
            return
        }
        violations.append(Violation(batch: checked, rule: rule, message: message))
    }

    private static func isBasalKind(_ dose: DoseEntry) -> Bool {
        dose.type != .bolus
    }

    private func basalDoses() -> [(raw: Data, dose: DoseEntry)] {
        held.filter { Self.isBasalKind($0.value) }.map { (raw: $0.key, dose: $0.value) }
            .sorted { ($0.dose.startDate, $0.dose.type == .tempBasal ? 0 : 1) < ($1.dose.startDate, $1.dose.type == .tempBasal ? 0 : 1) }
    }

    private mutating func checkWatermark() {
        let doses = basalDoses()
        for mutable in doses where mutable.dose.type == .tempBasal && mutable.dose.isMutable {
            for immutable in doses where !immutable.dose.isMutable && immutable.dose.endDate > mutable.dose.startDate {
                let rule = immutable.dose.type == .tempBasal ? 2 : 3
                fail(
                    rule,
                    "the immutable \(immutable.dose.type) of \(immutable.dose.startDate), ending \(immutable.dose.endDate), " +
                        "is stored with the temp basal of \(mutable.dose.startDate) still mutable: the watermark passes it"
                )
            }
        }
    }

    private mutating func checkAlignment() {
        let doses = basalDoses()

        for (raw, dose) in doses where dose.type == .tempBasal && !dose.isMutable {
            let duration = dose.endDate.timeIntervalSince(dose.startDate)
            let movedEarlier = mutableEnds[raw].map { dose.endDate < $0 } ?? false
            let delivered = (dose.deliveredUnits ?? 0) > 0
            let cutToItsStart = duration < 0.001 && (mutableDurations[raw] ?? 0) > 1
            guard (delivered && (duration <= 0 || (movedEarlier && duration < 1))) || cutToItsStart else {
                continue
            }
            fail(
                1,
                "the temp basal of \(dose.startDate) is final ending at \(dose.endDate), \(duration) s after its start, " +
                    "having delivered \(dose.deliveredUnits ?? 0) U: dropped as 0-duration, or cut to nothing"
            )
        }

        for (index, (_, dose)) in doses.enumerated() where dose.type == .tempBasal && index + 1 < doses.count {
            let next = doses[index + 1].dose

            if dose.endDate > next.startDate {
                fail(
                    1,
                    "the temp basal of \(dose.startDate) ends at \(dose.endDate), past the start of the \(next.type) of " +
                        "\(next.startDate): trimmed off it"
                )
            } else if next.type == .tempBasal, dose.endDate < next.startDate {
                if dose.isMutable {
                    fail(
                        1,
                        "the mutable temp basal of \(dose.startDate) ends at \(dose.endDate), before the temp basal of " +
                            "\(next.startDate) starts: the scheduled basal filled between them passes it"
                    )
                }
            }
        }

        let tempBasals = doses.filter { $0.dose.type == .tempBasal }
        for (first, second) in zip(tempBasals, tempBasals.dropFirst()) where first.dose.endDate == second.dose.startDate {
            for between in doses where between.dose.type != .tempBasal &&
                between.dose.startDate > first.dose.startDate && between.dose.startDate < second.dose.startDate
            {
                fail(
                    5,
                    "the \(between.dose.type) of \(between.dose.startDate) lies between the temp basals of " +
                        "\(first.dose.startDate) and \(second.dose.startDate), back to back"
                )
            }
        }
    }
}
