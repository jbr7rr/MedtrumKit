import Foundation
import LoopKit

struct LoopWatermark {
    struct Interval: Equatable {
        let type: DoseType
        var start: Date
        var end: Date
        let isMutable: Bool
    }

    private(set) var date: Date?

    private var held: [Data: Interval] = [:]

    /// How far before the watermark the pump events still reconciled reach (`pumpEventReconciliationWindow`, 3 h by
    /// default): kept for trimming the ones after them
    private static let retention: TimeInterval = 6 * 60 * 60

    init(date: Date? = nil) {
        self.date = date
    }

    var mutableBehind: [Date] {
        guard let date else {
            return []
        }
        return held.values.filter { $0.isMutable && $0.start < date }.map(\.start).sorted()
    }

    @discardableResult mutating func store(_ events: [NewPumpEvent], replacePendingEvents: Bool) -> [DoseEntry] {
        let before = date

        if replacePendingEvents {
            held = held.filter { !$0.value.isMutable }
        }

        var behind: [DoseEntry] = []
        for event in events {
            guard let dose = event.dose, dose.type != .bolus else {
                continue
            }
            if let stored = held[event.raw], !stored.isMutable {
                continue
            }
            if held[event.raw] == nil, let before, dose.startDate < before, dose.endDate > dose.startDate {
                behind.append(dose)
            }
            held[event.raw] = Interval(type: dose.type, start: dose.startDate, end: dose.endDate, isMutable: dose.isMutable)
        }

        let doses = held.values.sorted { $0.start < $1.start }
        let fetched = Self.reconciled(doses).filter { entry in before.map { entry.start >= $0 } ?? true }

        var latest = before
        var lastEnd = before ?? .distantPast
        for entry in fetched where entry.type != .resume {
            if entry.start.timeIntervalSince(lastEnd) > .ulpOfOne {
                latest = max(latest ?? entry.start, entry.start)
            }
            if !entry.isMutable, entry.end > entry.start {
                latest = max(latest ?? entry.end, entry.end)
            }
            lastEnd = entry.end
        }
        date = latest

        if let latest {
            let oldest = latest.addingTimeInterval(-Self.retention)
            held = held.filter { $0.value.end >= oldest || $0.value.isMutable }
        }
        return behind
    }

    static func reconciled(_ doses: [Interval]) -> [Interval] {
        var reconciled: [Interval] = []
        var lastSuspend: Interval?
        var lastBasal: Interval?

        for dose in doses {
            switch dose.type {
            case .bolus:
                continue
            case .basal,
                 .tempBasal:
                if lastSuspend == nil, let last = lastBasal {
                    let end = min(last.end, dose.start)
                    if end > last.start {
                        reconciled.append(Interval(type: last.type, start: last.start, end: end, isMutable: last.isMutable))
                    }
                } else if let suspend = lastSuspend, dose.type == .tempBasal {
                    reconciled.append(Interval(type: suspend.type, start: suspend.start, end: dose.start, isMutable: suspend.isMutable))
                    lastSuspend = nil
                }
                lastBasal = dose
            case .resume:
                if let suspend = lastSuspend {
                    reconciled.append(Interval(type: suspend.type, start: suspend.start, end: dose.start, isMutable: suspend.isMutable))
                    lastSuspend = nil
                    if let last = lastBasal {
                        lastBasal = last.end > dose.end ?
                            Interval(type: last.type, start: dose.end, end: last.end, isMutable: last.isMutable) : nil
                    }
                }
            case .suspend:
                if let last = lastBasal {
                    reconciled.append(Interval(type: last.type, start: last.start, end: min(last.end, dose.start), isMutable: last.isMutable))
                    if last.end <= dose.start {
                        lastBasal = nil
                    }
                }
                lastSuspend = dose
            }
        }

        if let suspend = lastSuspend {
            reconciled.append(Interval(type: suspend.type, start: suspend.start, end: suspend.start, isMutable: true))
        } else if let last = lastBasal, last.end > last.start {
            reconciled.append(last)
        }

        return reconciled
    }
}
